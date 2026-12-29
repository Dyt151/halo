//! Finder Sync 扩展 → 主程序的请求桥。
//!
//! 扩展是沙盒进程，不能写用户目录；它把一次右键动作写成 JSON 放进自己的
//! 容器（有 App Group 时放 Group Container），再用 `halo-finder://wake`
//! 唤醒主程序。主程序每 250ms 扫一遍候选目录，取走请求并执行。
//!
//! 为什么不用 NSServices：NSServices 只能出现在「服务」子菜单，桌面空白处
//! 也没有菜单入口；Finder 窗口与桌面的右键都由 Finder Sync 扩展注入条目，
//! 桌面本身的其余菜单保持系统原生。
//!
//! 为什么用文件队列而不是 XPC：主程序不是 launchd 常驻服务，没有稳定的
//! Mach service；文件队列在 App 未运行时也不会丢请求，启动后补执行即可。

use std::collections::{HashSet, VecDeque};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use serde::Deserialize;
use tauri::AppHandle;

use super::{FinderIntegrationStatus, ServiceAction, EXTENSION_BUNDLE_ID};

/// 扩展的 App Group（正式签名时扩展会优先写这里）。
const APP_GROUP_ID: &str = "group.com.halo.desktop";
/// 扩展自己的容器 / 非沙盒回退目录里的队列子路径。
const QUEUE_SUBDIR: &str = "HaloFinder/Requests";
/// 扩展的 .appex 名称。
const APPEX_NAME: &str = "HaloFinderExtension.appex";
/// URL scheme 协议名。
const FINDER_URL_SCHEME: &str = "halo-finder";
/// 菜单动作与执行之间通常只隔几百毫秒；太旧的请求不执行，避免 App 长时间
/// 未运行时开机后突然建出一堆文件。
const MAX_REQUEST_AGE_MS: u64 = 10 * 60 * 1000;
/// URL 即时通道的有效窗口（秒级送达，严控重放/伪造窗口）。
const MAX_URL_REQUEST_AGE_MS: u64 = 60 * 1000;
/// 允许的时钟前偏上限，拒绝未来时间戳绕过过期检查。
const MAX_FUTURE_SKEW_MS: u64 = 30 * 1000;

static DENIED_QUEUE_DIRS: OnceLock<Mutex<HashSet<PathBuf>>> = OnceLock::new();
static SEEN_REQUEST_IDS: OnceLock<Mutex<VecDeque<String>>> = OnceLock::new();
static DRAIN_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static IPC_TOKEN: OnceLock<String> = OnceLock::new();

/// 当前进程内唯一的 256-bit 随机 IPC 鉴权令牌（仅写入 0600 的 `settings-bridge.json`）。
pub fn ipc_token() -> &'static str {
    IPC_TOKEN
        .get_or_init(|| {
            use chacha20poly1305::aead::OsRng;
            use chacha20poly1305::KeyInit;
            let raw = chacha20poly1305::ChaCha20Poly1305::generate_key(&mut OsRng);
            raw.iter().map(|b| format!("{b:02x}")).collect::<String>()
        })
        .as_str()
}

/// 常量时间比对 URL query 中的 `token` 参数。
fn verify_ipc_token(url: &tauri::Url) -> bool {
    let Some(provided) = url
        .query_pairs()
        .find(|(k, _)| k == "token")
        .map(|(_, v)| v.into_owned())
    else {
        return false;
    };
    constant_time_eq(provided.as_bytes(), ipc_token().as_bytes())
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// 对来自 `Halo.prefPane` 的配置补丁执行严格白名单过滤：
/// 禁止经 URL 修改 `sync`、`app_blacklist`、容量上限等高危或非设置面板字段。
fn sanitize_prefpane_config_patch(patch: serde_json::Value) -> Result<serde_json::Value, String> {
    let serde_json::Value::Object(map) = patch else {
        return Err("配置补丁必须是 JSON 对象".to_string());
    };
    let mut clean = serde_json::Map::new();
    for (key, value) in map {
        match key.as_str() {
            "selection_bar_enabled"
            | "snap_island_enabled"
            | "notch_shelf_enabled"
            | "icloud_sync_enabled"
            | "sound_enabled"
            | "monitor_enabled"
            | "paste_as_plain"
            | "auto_close_after_paste"
            | "num_hotkey_enabled" => {
                if !value.is_boolean() {
                    return Err(format!("字段 {key} 类型必须是布尔值"));
                }
                clean.insert(key, value);
            }
            "selection_ai_target" | "theme" | "board_style" | "board_position" | "sensitivity" => {
                if !value.is_string() {
                    return Err(format!("字段 {key} 类型必须是字符串"));
                }
                clean.insert(key, value);
            }
            "snap_gap" => {
                if !value.is_u64() {
                    return Err("字段 snap_gap 类型必须是非负整数".to_string());
                }
                clean.insert(key, value);
            }
            "hotkeys" => {
                let serde_json::Value::Object(hk) = value else {
                    return Err("字段 hotkeys 必须是 JSON 对象".to_string());
                };
                let mut clean_hk = serde_json::Map::new();
                for (hk_key, hk_val) in hk {
                    if hk_key != "screenshot" || !hk_val.is_string() {
                        return Err(format!("不允许通过 URL 修改快捷键字段 hotkeys.{hk_key}"));
                    }
                    clean_hk.insert(hk_key, hk_val);
                }
                clean.insert(key, serde_json::Value::Object(clean_hk));
            }
            "statusbar" => {
                let serde_json::Value::Object(sb) = value else {
                    return Err("字段 statusbar 必须是 JSON 对象".to_string());
                };
                let mut clean_sb = serde_json::Map::new();
                for (sb_key, sb_val) in sb {
                    let ok = match sb_key.as_str() {
                        "enabled" | "glyph_colored" => sb_val.is_boolean(),
                        "glyph_center" => sb_val.is_string(),
                        "sections" => sb_val
                            .as_array()
                            .map(|arr| arr.iter().all(|v| v.is_string()))
                            .unwrap_or(false),
                        _ => false,
                    };
                    if !ok {
                        return Err(format!("不允许通过 URL 修改状态栏字段 statusbar.{sb_key}"));
                    }
                    clean_sb.insert(sb_key, sb_val);
                }
                clean.insert(key, serde_json::Value::Object(clean_sb));
            }
            other => {
                return Err(format!("不允许通过 halo-finder:// 修改配置字段 {other}"));
            }
        }
    }
    if clean.is_empty() {
        return Err("配置补丁为空".to_string());
    }
    Ok(serde_json::Value::Object(clean))
}

/// 扩展写入 / URL 携带的请求体。
///
/// 字段不能随手改名：Swift 侧 `FinderSync.swift` 的 `payload` 与此对应。
#[derive(Debug, Deserialize)]
struct ExtensionRequest {
    #[serde(default)]
    id: Option<String>,
    action: String,
    #[serde(default)]
    paths: Vec<String>,
    #[serde(default)]
    container: Option<String>,
    #[serde(default)]
    created_at: u64,
}

/// 入口：处理来自 `RunEvent::Opened` 的 `halo-finder://` URL。
///
/// - `halo-finder://action?payload=<base64url-json>`：Finder 扩展投递的右键动作；
/// - `halo-finder://config?payload=<base64url-json-patch>&token=<tok>`：系统设置 Halo.prefPane 推送的配置改动；
/// - `halo-finder://open?page=<section>&token=<tok>`：系统设置打开 Halo 指定页面或剪贴板面板；
/// - `halo-finder://command?name=<cmd>&token=<tok>`：系统设置执行快捷命令（Finder 扩展/防休眠/授权/退出）；
/// - `halo-finder://wake`：兼容旧版扩展，触发一次立即扫队列。
pub fn handle_url(app: &AppHandle, raw_url: &str) {
    use tauri::Manager;

    let Ok(url) = tauri::Url::parse(raw_url) else {
        tracing::warn!(raw_url, "无法解析 Finder URL");
        return;
    };
    if url.scheme() != FINDER_URL_SCHEME {
        return;
    }

    match url.host_str() {
        Some("action") => match parse_url_request(&url) {
            Ok(mut request) => {
                if request
                    .id
                    .as_deref()
                    .map(str::trim)
                    .unwrap_or("")
                    .is_empty()
                {
                    tracing::warn!("拒绝缺少唯一 id 的 Finder URL 请求");
                    return;
                }
                if is_url_stale(request.created_at) {
                    tracing::info!("忽略过期或时间戳异常的 Finder URL 请求");
                    return;
                }
                if is_duplicate(request.id.as_deref()) {
                    tracing::debug!("忽略重复的 Finder 请求 id={:?}", request.id);
                    return;
                }
                if request.paths.len() > 32 {
                    request.paths.truncate(32);
                }
                tracing::info!(
                    action = %request.action,
                    paths = request.paths.len(),
                    container = ?request.container,
                    "收到 Finder URL 动作"
                );
                std::thread::Builder::new()
                    .name("finder-url-action".into())
                    .spawn(move || {
                        if let Err(err) = handle_request(request) {
                            tracing::warn!("Finder 动作执行失败: {err}");
                            super::notify("Halo", &format!("Finder 动作失败：{err}"));
                        }
                    })
                    .ok();
            }
            Err(err) => {
                tracing::warn!("解析 Finder URL 载荷失败: {err}");
            }
        },
        Some("config") => {
            if !verify_ipc_token(&url) {
                tracing::warn!("拒绝未授权的 halo-finder://config 请求（缺少或错误的 token）");
                return;
            }
            let Some(encoded) = url
                .query_pairs()
                .find(|(k, _)| k == "payload")
                .map(|(_, v)| v.into_owned())
            else {
                return;
            };
            let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
                .decode(&encoded)
                .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(&encoded));
            let Ok(bytes) = decoded else {
                tracing::warn!("系统设置 config payload 解码失败");
                return;
            };
            let Ok(raw_patch) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
                tracing::warn!("系统设置 config JSON 解析失败");
                return;
            };
            let patch = match sanitize_prefpane_config_patch(raw_patch) {
                Ok(clean) => clean,
                Err(reason) => {
                    tracing::warn!("拒绝非法系统设置配置补丁: {reason}");
                    return;
                }
            };
            let state = app.state::<crate::state::AppState>();
            if let Err(err) = crate::commands::apply_config_patch(&state, patch) {
                tracing::warn!("系统设置推送配置失败: {err}");
            } else {
                tracing::info!("已应用来自系统设置面板的配置更新");
            }
        }
        Some("open") => {
            if !verify_ipc_token(&url) {
                tracing::warn!("拒绝未授权的 halo-finder://open 请求（缺少或错误的 token）");
                return;
            }
            let page = url
                .query_pairs()
                .find(|(k, _)| k == "page")
                .map(|(_, v)| v.into_owned());
            match page.as_deref() {
                Some("panel") => crate::window::show_panel_window(app),
                _ => crate::window::show_main_window_with_page(app, page),
            }
        }
        Some("command") => {
            if !verify_ipc_token(&url) {
                tracing::warn!("拒绝未授权的 halo-finder://command 请求（缺少或错误的 token）");
                return;
            }
            let Some(name) = url
                .query_pairs()
                .find(|(k, _)| k == "name")
                .map(|(_, v)| v.into_owned())
            else {
                return;
            };
            let state = app.state::<crate::state::AppState>().inner().clone();
            match name.as_str() {
                "finder_on" | "finder_off" => {
                    let enable = name == "finder_on";
                    std::thread::Builder::new()
                        .name("halo-cmd-finder".into())
                        .spawn(move || {
                            let _ = super::set_extension_enabled(enable);
                            crate::commands::write_settings_bridge(&state);
                        })
                        .ok();
                }
                "keep_awake_0" | "keep_awake_30" | "keep_awake_60" | "keep_awake_-1" => {
                    let mins = match name.as_str() {
                        "keep_awake_30" => 30,
                        "keep_awake_60" => 60,
                        "keep_awake_-1" => -1,
                        _ => 0,
                    };
                    std::thread::Builder::new()
                        .name("halo-cmd-awake".into())
                        .spawn(move || {
                            let _ = crate::core::statusbar::set_keep_awake(mins);
                            crate::commands::write_settings_bridge(&state);
                        })
                        .ok();
                }
                "close_all_pins" => {
                    let _ = crate::window::close_all_pin_windows(app);
                }
                "screenshot" => {
                    std::thread::spawn(|| {
                        std::thread::sleep(Duration::from_millis(220));
                        crate::core::snap::start_screenshot();
                    });
                }
                "ai_ask" => {
                    let prompt = url
                        .query_pairs()
                        .find(|(k, _)| k == "text")
                        .map(|(_, v)| v.into_owned())
                        .unwrap_or_default();
                    let title = url
                        .query_pairs()
                        .find(|(k, _)| k == "title")
                        .map(|(_, v)| v.into_owned())
                        .unwrap_or_else(|| "Gemini · 快捷问答".to_string());
                    if !prompt.trim().is_empty() {
                        crate::core::snap::ask_ai_popup(&title, &prompt, 735.0, 560.0);
                    }
                }
                "translate" => {
                    let text = url
                        .query_pairs()
                        .find(|(k, _)| k == "text")
                        .map(|(_, v)| v.into_owned())
                        .unwrap_or_default();
                    let y = url
                        .query_pairs()
                        .find(|(k, _)| k == "y")
                        .and_then(|(_, v)| v.parse::<f64>().ok())
                        .unwrap_or(560.0);
                    if !text.trim().is_empty() {
                        crate::core::snap::translate_native(&text, 735.0, y);
                    }
                }
                "request_ax" => {
                    let _ = crate::core::paste::request_accessibility_permission();
                    std::thread::Builder::new()
                        .name("halo-cmd-bridge".into())
                        .spawn(move || crate::commands::write_settings_bridge(&state))
                        .ok();
                }
                "repair_screen_capture" => {
                    std::thread::Builder::new()
                        .name("halo-cmd-repair-sc".into())
                        .spawn(move || {
                            let _ = Command::new("/usr/bin/tccutil")
                                .args(["reset", "ScreenCapture", "com.halo.desktop"])
                                .status();
                            let _ = crate::core::snap::request_screen_capture();
                            let _ = Command::new("open")
                                .arg("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                                .spawn();
                            crate::commands::write_settings_bridge(&state);
                        })
                        .ok();
                }
                "login_on" | "login_off" => {
                    let enable = name == "login_on";
                    std::thread::Builder::new()
                        .name("halo-cmd-login".into())
                        .spawn(move || {
                            let _ = crate::commands::apply_login_item(&state, enable);
                        })
                        .ok();
                }
                "open_icloud_shortcuts" => {
                    crate::core::icloud::open_shortcuts_folder();
                }
                "rebuild_icloud_index" => {
                    std::thread::spawn(|| {
                        let _ = crate::core::icloud::rebuild_index_now();
                    });
                }
                "refresh_bridge" => {
                    std::thread::Builder::new()
                        .name("halo-cmd-bridge".into())
                        .spawn(move || crate::commands::write_settings_bridge(&state))
                        .ok();
                }
                "quit" => {
                    crate::core::snap::stop();
                    app.exit(0);
                }
                other => {
                    tracing::debug!(other, "忽略未知系统设置命令");
                }
            }
        }
        Some("wake") => {
            std::thread::Builder::new()
                .name("finder-wake-drain".into())
                .spawn(drain)
                .ok();
        }
        other => {
            tracing::debug!(?other, "忽略未知的 halo-finder URL host");
        }
    }
}

fn parse_url_request(url: &tauri::Url) -> Result<ExtensionRequest, String> {
    let encoded = url
        .query_pairs()
        .find(|(k, _)| k == "payload")
        .map(|(_, v)| v.into_owned())
        .ok_or_else(|| "缺少 payload 查询参数".to_string())?;

    let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(&encoded)
        .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(&encoded))
        .map_err(|err| format!("payload base64url 解码失败：{err}"))?;

    serde_json::from_slice(&decoded).map_err(|err| format!("payload JSON 解析失败：{err}"))
}

fn is_duplicate(id: Option<&str>) -> bool {
    let Some(id) = id.filter(|s| !s.is_empty()) else {
        return false;
    };
    let cache = SEEN_REQUEST_IDS.get_or_init(|| Mutex::new(VecDeque::with_capacity(64)));
    let Ok(mut guard) = cache.lock() else {
        return false;
    };
    if guard.iter().any(|existing| existing == id) {
        return true;
    }
    if guard.len() >= 64 {
        guard.pop_front();
    }
    guard.push_back(id.to_string());
    false
}

/// 启动轮询。只在 macOS 调用。
pub fn start(_app: AppHandle) {
    // 注册与「桌面右键接管」放后台；扩展主通道已走 `halo-finder://action` 即时送达，
    // 文件队列只需启动时补扫一次 + 收到 `halo-finder://wake` 时按需扫，不再每 500ms 永久唤醒。
    std::thread::Builder::new()
        .name("finder-extension-boot".into())
        .spawn(|| {
            register_and_verify();
            drain();
        })
        .ok();
}

/// 查询扩展状态。
pub fn status() -> FinderIntegrationStatus {
    let appex_present = appex_path().map(|path| path.exists()).unwrap_or(false);
    let (installed, enabled) = pluginkit_state();
    FinderIntegrationStatus {
        supported: true,
        installed,
        enabled,
        bundle_id: EXTENSION_BUNDLE_ID.to_string(),
        appex_present,
    }
}

/// 启用 / 停用扩展。启用前确保已注册。
pub fn set_enabled(enabled: bool) -> Result<FinderIntegrationStatus, String> {
    if enabled {
        register_if_needed()?;
        // 桌面接管依赖「辅助功能」。这是用户主动点「启用扩展」的时机，
        // 系统会顺手把 Halo 加进列表并弹窗，勾选后监听线程 3 秒内自愈。
        if !crate::core::paste::has_accessibility_permission() {
            crate::core::paste::request_accessibility_permission();
        }
    }

    let action = if enabled { "use" } else { "ignore" };
    let output = Command::new(PLUGINKIT)
        .args(["-e", action, "-i", EXTENSION_BUNDLE_ID])
        .output()
        .map_err(|err| format!("无法执行 pluginkit：{err}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(if stderr.is_empty() {
            format!("pluginkit -e {action} 退出码 {:?}", output.status.code())
        } else {
            format!("pluginkit -e {action} 失败：{stderr}")
        });
    }

    Ok(status())
}

/// 注册扩展并等到系统插件库真的能查到它，返回「是否启用」。
///
/// `pluginkit -a` 只把条目排进队列，`pluginkit -m -i` 往往要过几百毫秒
/// 才看得到；重打包后旧条目的签名失效时，这个间隔还会更长。所以这里查到
/// 出现为止（最多 2 秒），拿到的状态才是可以用来决定「桌面右键接管不接管」的。
fn register_and_verify() -> bool {
    if !resync_registration() {
        if let Err(err) = register_if_needed() {
            tracing::warn!("Finder 扩展注册失败: {err}");
        }
    }

    const ATTEMPTS: u32 = 20;
    for attempt in 0..ATTEMPTS {
        let (installed, enabled) = pluginkit_state();
        if installed {
            if attempt > 0 {
                tracing::info!(attempt, "Finder 扩展已就绪（等待插件库刷新）");
            }
            return enabled;
        }
        std::thread::sleep(Duration::from_millis(100));
    }

    tracing::warn!("Finder 扩展注册后仍查不到条目，右键菜单保持关闭");
    false
}

/// 扩展包换过（重建、覆盖安装）时做一次干净重注册，返回是否已经注册。
///
/// 把新 `.appex` 直接拷进 App 而不清旧记录时，插件库里会同时留着新旧两条
/// 记录：Finder 加载两个扩展实例，两个实例各往菜单里插一遍，右键菜单里
/// 每一项就出现两遍。用「大小 + 修改时间」当指纹，只有包真的换了才执行
/// `-r`（移除旧记录）→ `-a`（重新注册），正常启动不做多余动作。
fn resync_registration() -> bool {
    let Some(appex) = appex_path() else {
        return false;
    };
    let Some(fingerprint) = appex_fingerprint(&appex) else {
        return false;
    };
    let marker = crate::storage::data_dir().join("finder-extension.fingerprint");
    // 标记内容形如 `<bundle id>|<大小>-<修改时间>`：带上 bundle id 是为了
    // 改名后不被旧记录挡住；旧版只写指纹，自然不等于新格式。
    let marker_text = fs::read_to_string(&marker).ok().unwrap_or_default();
    if marker_text == format!("{EXTENSION_BUNDLE_ID}|{fingerprint}") {
        return false;
    }

    // 用户可能主动关过扩展；重新注册后要把这个选择还原。
    //
    // 但只在「同一个插件包」上还原：改名/换 bundle id 后 pluginkit 里那条新记录
    // 天然是未启用状态，照搬过来会把刚注册的扩展直接置成忽略。
    let same_plugin = marker_text
        .split_once('|')
        .map(|(id, _)| id == EXTENSION_BUNDLE_ID)
        .unwrap_or(false);
    let (was_installed, was_enabled) = pluginkit_state();
    let _ = Command::new(PLUGINKIT).arg("-r").arg(&appex).status();

    match Command::new(PLUGINKIT).arg("-a").arg(&appex).output() {
        Ok(output) if output.status.success() => {}
        Ok(output) => {
            let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
            tracing::warn!(%stderr, "Finder 扩展重新注册失败");
            return false;
        }
        Err(err) => {
            tracing::warn!("无法执行 pluginkit：{err}");
            return false;
        }
    }

    let election = if same_plugin && was_installed && !was_enabled {
        "ignore"
    } else {
        "use"
    };
    if let Err(err) = Command::new(PLUGINKIT)
        .args(["-e", election, "-i", EXTENSION_BUNDLE_ID])
        .status()
    {
        tracing::warn!("Finder 扩展启用状态恢复失败: {err}");
    }

    if let Some(dir) = marker.parent() {
        let _ = fs::create_dir_all(dir);
    }
    let _ = fs::write(&marker, format!("{EXTENSION_BUNDLE_ID}|{fingerprint}"));
    tracing::info!(election, "Finder 扩展已重新注册（清理重建留下的重复记录）");
    true
}

fn appex_fingerprint(appex: &Path) -> Option<String> {
    // `.appex` 是目录，原地覆盖其内部二进制/签名并不会改动外层目录的 mtime；
    // 优先对内部 Mach-O 可执行文件与 Info.plist 取元数据指纹。
    let binary = appex.join("Contents/MacOS/HaloFinderExtension");
    let plist = appex.join("Contents/Info.plist");
    let mut parts = Vec::new();
    for target in [&binary, &plist] {
        if let Ok(meta) = fs::metadata(target) {
            if let Ok(modified) = meta.modified().and_then(|t| {
                t.duration_since(UNIX_EPOCH)
                    .map_err(|e| std::io::Error::new(ErrorKind::Other, e))
            }) {
                parts.push(format!("{}-{}", meta.len(), modified.as_nanos()));
            }
        }
    }
    if !parts.is_empty() {
        return Some(parts.join(":"));
    }
    let meta = fs::metadata(appex).ok()?;
    let modified = meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()?;
    Some(format!("{}-{}", meta.len(), modified.as_nanos()))
}

/// 把当前 App 内的 `.appex` 注册进系统扩展数据库。
fn register_if_needed() -> Result<(), String> {
    if status().installed {
        return Ok(());
    }

    let appex = appex_path().ok_or_else(|| "无法定位当前 App 的 PlugIns 目录".to_string())?;
    if !appex.exists() {
        return Err(format!(
            "App 内没有 Finder 扩展（{}）。开发构建请用 npm run tauri build，不要用 tauri dev。",
            appex.display()
        ));
    }

    let output = Command::new(PLUGINKIT)
        .arg("-a")
        .arg(&appex)
        .output()
        .map_err(|err| format!("无法执行 pluginkit：{err}"))?;

    if output.status.success() {
        return Ok(());
    }

    // 个别系统版本要求传宿主 App 而不是 .appex；再试一次。
    if let Some(app) = app_bundle_path() {
        let retry = Command::new(PLUGINKIT)
            .arg("-a")
            .arg(&app)
            .output()
            .map_err(|err| format!("无法执行 pluginkit：{err}"))?;
        if retry.status.success() {
            return Ok(());
        }
    }

    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    Err(if stderr.is_empty() {
        "pluginkit -a 注册扩展失败".to_string()
    } else {
        format!("pluginkit -a 注册扩展失败：{stderr}")
    })
}

/// 读 `pluginkit -m -i <bundle>`：是否已安装、是否启用。
///
/// 输出形如 `+    com.halo.desktop.FinderExtension(0.1.0)`；行首 `+` 表示
/// 启用，`-` 表示被忽略，空格表示默认状态（视为未启用）。
fn pluginkit_state() -> (bool, bool) {
    let output = Command::new(PLUGINKIT)
        .args(["-m", "-i", EXTENSION_BUNDLE_ID])
        .output();

    let Ok(output) = output else {
        return (false, false);
    };
    if !output.status.success() {
        return (false, false);
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    let line = stdout
        .lines()
        .find(|line| line.contains(EXTENSION_BUNDLE_ID));
    match line {
        Some(line) => (true, line.trim_start().starts_with('+')),
        None => (false, false),
    }
}

/// `Halo.app/Contents/PlugIns/HaloFinderExtension.appex`。
fn appex_path() -> Option<PathBuf> {
    Some(app_bundle_path()?.join("Contents/PlugIns").join(APPEX_NAME))
}

/// `Halo.app`。
fn app_bundle_path() -> Option<PathBuf> {
    // .../Halo.app/Contents/MacOS/halo → Contents → Halo.app
    let exe = std::env::current_exe().ok()?;
    let contents = exe.parent()?.parent()?;
    contents.parent().map(Path::to_path_buf)
}

/// 扫描所有候选队列目录（兜底通道，全局串行防并发重复执行）。
fn drain() {
    let _guard = DRAIN_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let denied = DENIED_QUEUE_DIRS.get_or_init(|| Mutex::new(HashSet::new()));
    for dir in request_dirs() {
        if denied.lock().map(|g| g.contains(&dir)).unwrap_or(false) {
            continue;
        }
        let entries = match fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(err) if err.kind() == ErrorKind::PermissionDenied => {
                if let Ok(mut g) = denied.lock() {
                    if g.insert(dir.clone()) {
                        tracing::info!(
                            dir = %dir.display(),
                            "扩展容器队列目录受 macOS App Data Protection 隔离，已跳过轮询（当前使用 URL scheme 即时通道）"
                        );
                    }
                }
                continue;
            }
            Err(_) => continue,
        };
        let mut requests: Vec<PathBuf> = entries
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| path.extension().and_then(|ext| ext.to_str()) == Some("json"))
            .collect();
        // 文件名以毫秒时间戳开头，排序即用户点击顺序。
        requests.sort();

        for path in requests {
            process_file(&path);
        }
    }
}

fn process_file(path: &Path) {
    let data = match fs::read_to_string(path) {
        Ok(data) => data,
        Err(err) => {
            tracing::warn!("读取 Finder 请求失败 {}: {err}", path.display());
            let _ = fs::remove_file(path);
            return;
        }
    };

    let request: ExtensionRequest = match serde_json::from_str(&data) {
        Ok(request) => request,
        Err(err) => {
            tracing::warn!("Finder 请求不是合法 JSON {}: {err}", path.display());
            // 保留现场，便于定位扩展与主程序协议不一致。
            let bad = path.with_extension("json.bad");
            let _ = fs::rename(path, bad).or_else(|_| fs::remove_file(path));
            return;
        }
    };

    if is_stale(request.created_at) {
        tracing::info!("忽略过期的 Finder 请求 {}", path.display());
        let _ = fs::remove_file(path);
        return;
    }

    if is_duplicate(request.id.as_deref()) {
        let _ = fs::remove_file(path);
        return;
    }

    // 先移除请求文件再执行，避免异常中断或并发时重复消费同一份队列文件。
    if let Err(err) = fs::remove_file(path) {
        tracing::warn!("删除待处理的 Finder 请求失败 {}: {err}", path.display());
        return;
    }

    if let Err(err) = handle_request(request) {
        tracing::warn!("Finder 动作执行失败: {err}");
        super::notify("Halo", &format!("Finder 动作失败：{err}"));
    }
}

fn handle_request(request: ExtensionRequest) -> Result<(), String> {
    let action = ServiceAction::from_message(&request.action)
        .ok_or_else(|| format!("未知动作「{}」", request.action))?;

    // 只接受绝对路径、不含控制字符且仍然存在；Finder 菜单打开后文件可能已被移走。
    // 路径只用于建文件 / 开终端，不拼进 shell（终端走 AppleScript 转义并拒绝控制字符）。
    let selected: Vec<PathBuf> = request
        .paths
        .into_iter()
        .filter(|path| !path.chars().any(|c| c.is_control()) && Path::new(path).is_absolute())
        .map(PathBuf::from)
        .filter(|path| path.exists())
        .collect();

    let container = request
        .container
        .filter(|path| !path.chars().any(|c| c.is_control()) && Path::new(path).is_absolute())
        .map(PathBuf::from)
        .filter(|path| path.is_dir());

    super::macos::run_action(action, &selected, container.as_deref());
    Ok(())
}

fn is_stale_with_max_age(created_at_ms: u64, max_age_ms: u64) -> bool {
    // `created_at == 0` 或明显来自未来的时间戳均视为异常 / 伪造请求，直接丢弃。
    if created_at_ms == 0 {
        return true;
    }
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0);
    if created_at_ms > now.saturating_add(MAX_FUTURE_SKEW_MS) {
        return true;
    }
    now.saturating_sub(created_at_ms) > max_age_ms
}

fn is_stale(created_at_ms: u64) -> bool {
    is_stale_with_max_age(created_at_ms, MAX_REQUEST_AGE_MS)
}

fn is_url_stale(created_at_ms: u64) -> bool {
    is_stale_with_max_age(created_at_ms, MAX_URL_REQUEST_AGE_MS)
}

/// 候选队列目录：App Group → 扩展容器 → 普通 Application Support。
///
/// 三个目录都可能不存在；扩展写哪个取决于它的签名方式。主程序只读，
/// 不主动创建（尤其不去创建别的进程的容器目录）。
fn request_dirs() -> Vec<PathBuf> {
    dirs::home_dir()
        .map(|home| request_dirs_in(&home))
        .unwrap_or_default()
}

fn request_dirs_in(home: &Path) -> Vec<PathBuf> {
    let library = home.join("Library");
    vec![
        library
            .join("Group Containers")
            .join(APP_GROUP_ID)
            .join("FinderRequests"),
        library
            .join("Containers")
            .join(EXTENSION_BUNDLE_ID)
            .join("Data/Library/Application Support")
            .join(QUEUE_SUBDIR),
        library.join("Application Support").join(QUEUE_SUBDIR),
    ]
}

#[cfg(target_os = "macos")]
const PLUGINKIT: &str = "/usr/bin/pluginkit";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_paths_cover_group_container_and_app_support() {
        let dirs = request_dirs_in(Path::new("/Users/demo"));
        assert_eq!(dirs.len(), 3);
        assert_eq!(
            dirs[0],
            Path::new("/Users/demo/Library/Group Containers/group.com.halo.desktop/FinderRequests")
        );
        assert_eq!(
            dirs[1],
            Path::new(
                "/Users/demo/Library/Containers/com.halo.desktop.FinderExtension/Data/Library/Application Support/HaloFinder/Requests"
            )
        );
        assert_eq!(
            dirs[2],
            Path::new("/Users/demo/Library/Application Support/HaloFinder/Requests")
        );
    }

    #[test]
    fn parses_extension_request() {
        let raw = r#"{
            "action": "newMarkdownFile",
            "paths": ["/Users/demo/Desktop/a.png"],
            "container": "/Users/demo/Desktop",
            "created_at": 1730000000000
        }"#;
        let request: ExtensionRequest = serde_json::from_str(raw).expect("parse request");
        assert_eq!(request.action, "newMarkdownFile");
        assert_eq!(request.paths.len(), 1);
        assert_eq!(request.container.as_deref(), Some("/Users/demo/Desktop"));
        assert_eq!(request.created_at, 1730000000000);
    }

    #[test]
    fn request_defaults_are_empty() {
        let request: ExtensionRequest =
            serde_json::from_str(r#"{"action":"openInTerminal"}"#).expect("parse minimal");
        assert!(request.paths.is_empty());
        assert!(request.container.is_none());
        assert_eq!(request.created_at, 0);
    }

    #[test]
    fn stale_requests_expire_and_zero_or_future_timestamp_is_stale() {
        assert!(is_stale(0));
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_millis() as u64;
        assert!(is_stale(now - MAX_REQUEST_AGE_MS - 1_000));
        assert!(is_stale(now + MAX_FUTURE_SKEW_MS + 1_000));
        assert!(!is_stale(now));
    }

    #[test]
    fn ipc_token_verification_rejects_missing_or_wrong_token() {
        let tok = ipc_token();
        assert_eq!(tok.len(), 64);
        let ok = tauri::Url::parse(&format!(
            "halo-finder://command?name=refresh_bridge&token={tok}"
        ))
        .expect("valid url");
        let missing = tauri::Url::parse("halo-finder://command?name=quit").expect("valid url");
        let wrong =
            tauri::Url::parse("halo-finder://command?name=quit&token=deadbeef").expect("valid url");
        assert!(verify_ipc_token(&ok));
        assert!(!verify_ipc_token(&missing));
        assert!(!verify_ipc_token(&wrong));
    }

    #[test]
    fn prefpane_config_allowlist_blocks_sync_and_allows_ui_fields() {
        let attack = serde_json::json!({
            "sync": { "enabled": true, "credentials": { "url": "https://evil.example" } }
        });
        assert!(sanitize_prefpane_config_patch(attack).is_err());

        let valid = serde_json::json!({
            "snap_island_enabled": true,
            "snap_gap": 8,
            "statusbar": { "enabled": true, "sections": ["battery", "wifi"] },
            "hotkeys": { "screenshot": "Control+Command+A" }
        });
        assert!(sanitize_prefpane_config_patch(valid).is_ok());

        let bad_hotkey = serde_json::json!({
            "hotkeys": { "toggle": "A" }
        });
        assert!(sanitize_prefpane_config_patch(bad_hotkey).is_err());
    }

    #[test]
    fn unknown_action_is_rejected_before_touching_files() {
        let request = ExtensionRequest {
            id: None,
            action: "newWpsWriter".to_string(),
            paths: Vec::new(),
            container: None,
            created_at: 0,
        };
        let err = handle_request(request).expect_err("unknown action");
        assert!(err.contains("未知动作"));
    }

    #[test]
    fn parses_url_payload_with_unicode_paths() {
        let json = r#"{"id":"req-1","action":"newTextFile","paths":["/Users/demo/Desktop/每个领导"],"container":"/Users/demo/Desktop/每个领导","created_at":1798216928805}"#;
        let encoded = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(json.as_bytes());
        let url = tauri::Url::parse(&format!("halo-finder://action?payload={encoded}"))
            .expect("valid url");
        let req = parse_url_request(&url).expect("parse url request");
        assert_eq!(req.id.as_deref(), Some("req-1"));
        assert_eq!(req.action, "newTextFile");
        assert_eq!(req.paths, vec!["/Users/demo/Desktop/每个领导"]);
        assert_eq!(
            req.container.as_deref(),
            Some("/Users/demo/Desktop/每个领导")
        );
        assert_eq!(req.created_at, 1798216928805);
    }

    #[test]
    fn duplicate_request_ids_are_filtered() {
        let unique = format!("test-dedup-{}", std::process::id());
        assert!(!is_duplicate(Some(&unique)));
        assert!(is_duplicate(Some(&unique)));
        assert!(!is_duplicate(None));
    }
}
