//! iCloud 散件真相源 + 本地可重建 SQLite 索引 + iPhone 双向联动。
//!
//! 核心架构（不直接放 SQLite `.db` 到云盘，改用不可变内容寻址散件）：
//! - `Halo/vault/items/YYYY-MM/<hash>.json`：每条剪贴板一个独立小文件（只增不原地改，零冲突）；
//! - `Halo/vault/meta/<hash>.json`：置顶 / 收藏 / 标签状态（带 `updated_at` LWW 合并）；
//! - `Halo/vault/files/<hash>.<ext>`：内容寻址图片实体（去重，无引用自动回收）；
//! - `Halo/vault/tombstones/<hash>.del`：删除墓碑（删除时间戳 ms）；
//! - 滚动策略：普通散件保留 **30 天**，**收藏与置顶永久保留**；按用户信任 iCloud 加密的要求，
//!   所有条目（含密码/密钥标记条目）均同步进散件库；
//! - 本地 SQLite (`clips.db`) 彻底降级为可随时删除重建的本地加速索引：
//!   启动时若发现本地库为空且 iCloud 散件存在，自动 1–2 秒重建全库；也支持随时一键「重建索引」。
//! - 同时完整保留 iPhone 零配置联动入口：`收件箱/`、`最近图片/`（+ `最新截图.png`）、
//!   `最近文本.json`、`收藏夹.md` 与 3 枚 Apple 签名 `.shortcut`。

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::core::clipboard::types::{
    ClipContent, ClipEvent, ClipItem, ContentType, HistoryQuery, SyncState,
};
use crate::state::AppState;

const SUBDIR_VAULT: &str = "vault";
const SUBDIR_VAULT_ITEMS: &str = "vault/items";
const SUBDIR_VAULT_META: &str = "vault/meta";
const SUBDIR_VAULT_FILES: &str = "vault/files";
const SUBDIR_VAULT_ICONS: &str = "vault/icons";
const SUBDIR_VAULT_TOMBSTONES: &str = "vault/tombstones";
const FILE_VAULT_CONFIG: &str = "vault/config.json";
const SUBDIR_INBOX: &str = "收件箱";
const SUBDIR_IMAGES: &str = "最近图片";
const SUBDIR_SHORTCUTS: &str = "iPhone快捷指令";
const FILE_RECENT_TEXTS: &str = "最近文本.json";
const FILE_FAVORITES_MD: &str = "收藏夹.md";
const FILE_LATEST_SHOT: &str = "最新截图.png";

/// 普通散件在 iCloud 保留天数（收藏与置顶永久保留，不受此限制）。
pub const VAULT_RETENTION_DAYS: i64 = 30;
const VAULT_RETENTION_MS: i64 = VAULT_RETENTION_DAYS * 86_400 * 1000;
const TOMBSTONE_RETENTION_MS: i64 = 35 * 86_400 * 1000;
/// 刚写入 `vault/files/` 的图片文件在 10 分钟内豁免孤儿清理，
/// 防止刚截屏落盘尚未写完 JSON 散件或用户按 ⌘Z 撤销时被误清。
const VAULT_FILE_GRACE_SECS: u64 = 600;
const SHORTCUTS_VERSION_MARKER: &str = ".shortcuts-version";
const MAX_RECENT_TEXTS: usize = 40;
const MAX_RECENT_IMAGES: usize = 20;
const MAX_INBOX_TEXT_BYTES: u64 = 256 * 1024;
const PRUNE_INTERVAL_SECS: u64 = 1800;

static HOST_STATE: OnceLock<AppState> = OnceLock::new();
static ENABLED: AtomicBool = AtomicBool::new(false);
static EXPORT_GEN: AtomicU64 = AtomicU64::new(0);
static LAST_PRUNE_SECS: AtomicU64 = AtomicU64::new(0);
static FSEVENT_PENDING: AtomicBool = AtomicBool::new(false);
static FSEVENT_RUNNING: AtomicBool = AtomicBool::new(false);
static INBOX_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
/// 串行化 set_enabled / stop 的启停切换，避免并发调用重复起 boot 线程与 watcher。
static WATCHER_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
/// 串行化散件文件写入/删除，避免同一 hash 的写与删、过期清理互相竞态。
static VAULT_IO_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static ATOMIC_WRITE_SEQ: AtomicU64 = AtomicU64::new(0);

fn vault_io_guard() -> std::sync::MutexGuard<'static, ()> {
    VAULT_IO_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}
static VAULT_SYNC_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static SEEN_VAULT_FILES: OnceLock<Mutex<HashMap<PathBuf, (u64, u64)>>> = OnceLock::new();
static LATEST_SHOT_HASH: OnceLock<Mutex<String>> = OnceLock::new();

#[cfg(target_os = "macos")]
extern "C" {
    fn halo_icloud_watch_start(
        inbox_dir_utf8: *const std::os::raw::c_char,
        vault_dir_utf8: *const std::os::raw::c_char,
    );
    fn halo_icloud_watch_stop();
    fn halo_icloud_start_download(path_utf8: *const std::os::raw::c_char);
    fn halo_notch_shelf_stage_file(path_utf8: *const std::os::raw::c_char, move_file: bool);
}

// ── 散件数据模型 ──────────────────────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub(crate) enum VaultPayload {
    Text {
        value: String,
    },
    Html {
        value: String,
    },
    Image {
        file: String,
        width: u32,
        height: u32,
    },
    Files {
        paths: Vec<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct VaultPiece {
    pub version: u32,
    pub hash: String,
    pub payload: VaultPayload,
    pub source_app: Option<String>,
    /// 来源 App 图标文件名（如 `com.apple.Safari.png`，存在 `vault/icons/`，重建时恢复彩色图标）。
    #[serde(default)]
    pub icon_file: Option<String>,
    /// 图片条目的 OCR 识别文本（重建时一并恢复图片摘要与 FTS5 搜图能力）。
    #[serde(default)]
    pub ocr_text: Option<String>,
    pub created_at: i64,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub favorite: bool,
    #[serde(default)]
    pub sensitive: bool,
    #[serde(default)]
    pub tag: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct VaultMeta {
    pub hash: String,
    pub pinned: bool,
    pub favorite: bool,
    pub tag: Option<String>,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct RebuildReport {
    pub restored: usize,
    pub images: usize,
    pub tombstones: usize,
}

/// 定位当前 Mac 可用的 iCloud 联动根目录。
///
/// 优先放在 iCloud 云盘顶层 `iCloud 云盘/Halo`（`com~apple~CloudDocs/Halo`），
/// 在访达与 iPhone「文件」App 打开一眼可见，且全部散件与图片原图单份存放不重复；
/// 仅当 `com~apple~CloudDocs` 不存在时退回到 `快捷指令/Halo`。
pub fn icloud_root() -> Option<PathBuf> {
    let home = dirs::home_dir()?;
    let mobile = home.join("Library/Mobile Documents");
    let cloud_docs = mobile.join("com~apple~CloudDocs");
    if cloud_docs.is_dir() {
        return Some(cloud_docs.join("Halo"));
    }
    let shortcuts_docs = mobile.join("iCloud~is~workflow~my~workflows/Documents");
    if shortcuts_docs.is_dir() {
        return Some(shortcuts_docs.join("Halo"));
    }
    None
}

/// 判断给定根目录是否位于顶层 `iCloud 云盘`（`com~apple~CloudDocs`）。
pub(crate) fn is_cloud_docs_root(root: &Path) -> bool {
    root.to_string_lossy().contains("com~apple~CloudDocs")
}

/// 判断给定路径是否属于 iCloud 散件库原图目录（`.../vault/files/...`）。
/// 本机 SQLite 容量淘汰与本地清空必须跳过此类路径，交由 `icloud` 按 30 天 + 收藏永久规则统一回收。
pub fn is_vault_file_path(path: &Path) -> bool {
    if let Some(root) = icloud_root() {
        if path.starts_with(root.join(SUBDIR_VAULT_FILES)) {
            return true;
        }
    }
    let s = path.to_string_lossy();
    s.contains("Library/Mobile Documents/") && s.contains("/vault/files/")
}

/// 当前新捕获/接收的图片应当直接落盘的目录：
/// - iCloud 散件库已开启且可用：直接写入 `iCloud 云盘/Halo/vault/files/`（本机零双份拷贝）；
/// - 否则退回本机 `~/.halo/data/files/`。
pub fn active_image_storage_dir() -> PathBuf {
    if ENABLED.load(Ordering::SeqCst) {
        if let Some(root) = icloud_root() {
            let dir = root.join(SUBDIR_VAULT_FILES);
            if fs::create_dir_all(&dir).is_ok() {
                return dir;
            }
        }
    }
    crate::storage::files_dir()
}

/// 从 `iCloud 云盘/Halo/vault/config.json` 读取用户配置（本地库被删或换机时自动恢复）。
pub fn load_vault_config() -> Option<crate::config::settings::Config> {
    let root = icloud_root()?;
    let path = root.join(FILE_VAULT_CONFIG);
    let bytes = fs::read(&path).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// 将当前用户配置镜像保存到 `iCloud 云盘/Halo/vault/config.json`，保证重建本地索引时零设置丢失。
pub fn sync_config_to_vault(config: &crate::config::settings::Config) {
    let Some(root) = icloud_root() else {
        return;
    };
    let path = root.join(FILE_VAULT_CONFIG);
    if let Ok(bytes) = serde_json::to_vec_pretty(config) {
        if atomic_write(&path, &bytes).is_ok() {
            record_seen_file(&path);
        }
    }
}

/// 本机是否已挂载 iCloud Drive。
pub fn is_available() -> bool {
    icloud_root().is_some()
}

/// 统计当前 iCloud 散件库里的条目总数（供系统设置面板展示）。
pub fn vault_item_count() -> usize {
    let Some(root) = icloud_root() else {
        return 0;
    };
    list_vault_item_files(&root).len()
}

/// 启动时注册 `AppState` 并按配置启停 iCloud 散件库与联动。
pub fn init(state: AppState, enabled: bool) {
    let _ = HOST_STATE.set(state);
    set_enabled(enabled);
}

/// 热切换 iCloud 联动开关。
pub fn set_enabled(enabled: bool) {
    let _guard = WATCHER_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let prev = ENABLED.swap(enabled, Ordering::SeqCst);
    if enabled == prev {
        // 幂等：配置补丁每次都会调用本函数，状态未变时不要重启 watcher / 全库扫描。
        return;
    }
    if !enabled {
        stop_watcher();
        tracing::info!("iCloud 散件库与跨设备联动已关闭");
        return;
    }

    let Some(root) = icloud_root() else {
        ENABLED.store(false, Ordering::SeqCst);
        tracing::info!("未检测到 iCloud Drive 目录，跳过启用 iCloud 散件库");
        return;
    };

    if let Err(err) = ensure_layout(&root) {
        ENABLED.store(false, Ordering::SeqCst);
        tracing::warn!("创建 iCloud 散件库目录失败: {err}");
        return;
    }

    let root_boot = root.clone();
    std::thread::Builder::new()
        .name("halo-icloud-boot".into())
        .spawn(move || {
            // boot 线程排队期间用户可能已关闭开关：在 WATCHER_LOCK 下重检并启动，
            // 防止并发 set_enabled(false)/stop() 先执行 stop_watcher 后再起一个泄漏的 FSEventStream。
            {
                let _guard = WATCHER_LOCK
                    .get_or_init(|| Mutex::new(()))
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                if !ENABLED.load(Ordering::SeqCst) {
                    return;
                }
                start_watcher(&root_boot);
            }
            if let Some(state) = HOST_STATE.get() {
                // 确保用户配置始终备份在 `vault/config.json`（重建本地索引时保留横排卡片/快捷键/状态栏等全部设置）。
                let cfg_path = root_boot.join(FILE_VAULT_CONFIG);
                if !cfg_path.is_file() {
                    sync_config_to_vault(&state.config.get());
                } else {
                    record_seen_file(&cfg_path);
                }
                let local_count = state.history.stats().map(|s| s.total).unwrap_or(0);
                let has_vault_items = !list_vault_item_files(&root_boot).is_empty();
                let missing_local_imgs =
                    local_count > 0 && state.history.has_missing_local_images();

                if has_vault_items && (local_count == 0 || missing_local_imgs) {
                    // 若库非空但存在失效的本机旧图路径，先将未落盘的近期有效文本补入散件，
                    // 再滚动清理过期散件，最后整库干净重建，确保零失效图片卡片。
                    if local_count > 0 {
                        backfill_vault_from_local(state, &root_boot);
                    }
                    prune_expired_vault(Some(state), &root_boot, true);
                    let report = rebuild_index_from_dir(state, &root_boot);
                    tracing::info!(
                        restored = report.restored,
                        images = report.images,
                        missing_local_imgs,
                        "已自动从 iCloud 散件库重建本地索引（图片直读云盘原图）"
                    );
                } else {
                    // 正常启动：先清理超过 30 天的散件并同步剔除本地过期索引，
                    // 再吸收其他设备散件与墓碑，把本机近 30 天 + 收藏置顶补齐到散件库，
                    // 并把仍指向 `~/.halo/data/files/` 的旧图行改指到云盘原图、释放本机双份副本。
                    prune_expired_vault(Some(state), &root_boot, true);
                    pull_vault_changes_in_dir(state, &root_boot);
                    backfill_vault_from_local(state, &root_boot);
                    migrate_local_image_rows_to_vault(state, &root_boot);
                }
                process_inbox_in_dir(state, &root_boot);
                export_iphone_views(state, &root_boot);
                // 清理旧版「多设备同步」目录里的遗留快照，保持 iCloud 清爽
                let legacy_sync = root_boot.join("多设备同步");
                if legacy_sync.is_dir() {
                    let _ = fs::remove_dir_all(&legacy_sync);
                }
                crate::commands::write_settings_bridge(state);
            }
        })
        .ok();

    let root_sc = root.clone();
    std::thread::Builder::new()
        .name("halo-icloud-shortcuts".into())
        .spawn(move || {
            if ENABLED.load(Ordering::SeqCst) {
                ensure_iphone_shortcuts(&root_sc);
            }
        })
        .ok();

    tracing::info!(dir = %root.display(), "iCloud 散件库（30 天滚动 + 收藏永久）已启动");
}

/// 退出前释放原生 FSEvents 监听。
pub fn stop() {
    let _guard = WATCHER_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    ENABLED.store(false, Ordering::SeqCst);
    stop_watcher();
}

/// 单条新剪贴板入库（或重复复制置顶）后异步落盘散件，并防抖刷新 iPhone 视图。
pub fn write_clip_piece(item: ClipItem) {
    if !ENABLED.load(Ordering::SeqCst) {
        return;
    }
    let Some(root) = icloud_root() else {
        return;
    };
    std::thread::spawn(move || {
        // overwrite=true：当旧记录被再次复制置顶时同步刷新 `created_at`（跨月时清掉旧月份分桶，防止过早按旧日期过期）
        let _ = write_piece_to_vault(&root, &item, None, true);
        prune_expired_vault(HOST_STATE.get(), &root, false);
    });
    schedule_iphone_export();
}

/// 图片条目完成 OCR 后，把识别文本补写进对应散件，重建索引时保留搜图与摘要能力。
pub fn sync_clip_ocr(state: &AppState, id: i64, ocr_text: String) {
    if !ENABLED.load(Ordering::SeqCst) || ocr_text.trim().is_empty() {
        return;
    }
    let Ok(item) = state.history.get(id) else {
        return;
    };
    let Some(root) = icloud_root() else {
        return;
    };
    std::thread::spawn(move || {
        let _ = write_piece_to_vault(&root, &item, Some(ocr_text), true);
    });
}

/// 置顶 / 收藏 / 标签变更后同步更新对应散件的独立 meta 文件，并刷新 iPhone 视图。
pub fn sync_clip_meta(state: &AppState, id: i64) {
    if !ENABLED.load(Ordering::SeqCst) {
        return;
    }
    let Ok(item) = state.history.get(id) else {
        return;
    };
    let Some(root) = icloud_root() else {
        return;
    };
    std::thread::spawn(move || {
        // 先确保主散件存在（收藏了一条超过 30 天的本地老记录也能立刻进 iCloud 永久保留！）
        let _ = write_piece_to_vault(&root, &item, None, false);
        let meta = VaultMeta {
            hash: item.hash.clone(),
            pinned: item.pinned,
            favorite: item.favorite,
            tag: item.tag.clone(),
            updated_at: now_ms(),
        };
        let _ = write_meta_to_vault(&root, &meta);
    });
    schedule_iphone_export();
}

/// 单条删除后在 iCloud 散件库落墓碑并移除对应散件文件。
pub fn delete_clip_piece(hash: String) {
    if !ENABLED.load(Ordering::SeqCst) || !is_safe_vault_hash(&hash) {
        return;
    }
    let Some(root) = icloud_root() else {
        return;
    };
    std::thread::spawn(move || {
        let _io_guard = vault_io_guard();
        let deleted_at = now_ms();
        let tomb_path = root
            .join(SUBDIR_VAULT_TOMBSTONES)
            .join(format!("{hash}.del"));
        let _ = atomic_write(&tomb_path, deleted_at.to_string().as_bytes());
        record_seen_file(&tomb_path);
        remove_piece_files_for_hash_unlocked(&root, &hash);
    });
    schedule_iphone_export();
}

/// 清空历史后同步把 30 天内现有散件全部打墓碑移除。
pub fn clear_vault_with_hashes(hashes: Vec<String>) {
    if !ENABLED.load(Ordering::SeqCst) {
        return;
    }
    let Some(root) = icloud_root() else {
        return;
    };
    std::thread::spawn(move || {
        let _io_guard = vault_io_guard();
        let deleted_at = now_ms();
        let tomb_dir = root.join(SUBDIR_VAULT_TOMBSTONES);
        let _ = fs::create_dir_all(&tomb_dir);
        for hash in hashes {
            if !is_safe_vault_hash(&hash) {
                continue;
            }
            let tomb_path = tomb_dir.join(format!("{hash}.del"));
            let _ = atomic_write(&tomb_path, deleted_at.to_string().as_bytes());
            record_seen_file(&tomb_path);
            remove_piece_files_for_hash_unlocked(&root, &hash);
        }
        prune_orphan_vault_files(&root, true);
    });
    schedule_iphone_export();
}

/// 手动触发「从 iCloud 散件库重建本地 SQLite 索引」（供系统设置面板按钮调用）。
pub fn rebuild_index_now() -> Option<RebuildReport> {
    let state = HOST_STATE.get()?;
    let root = icloud_root()?;
    prune_expired_vault(None, &root, true);
    let report = rebuild_index_from_dir(state, &root);
    export_iphone_views(state, &root);
    crate::commands::write_settings_bridge(state);
    crate::core::services::notify(
        "已从 iCloud 重建本地索引",
        &format!(
            "恢复 {} 条记录（含 {} 张图片）",
            report.restored, report.images
        ),
    );
    Some(report)
}

/// 防抖调度一次 iPhone 视图导出（1.5 秒合并窗口）。
pub fn schedule_export() {
    schedule_iphone_export();
}

fn schedule_iphone_export() {
    if !ENABLED.load(Ordering::SeqCst) {
        return;
    }
    let gen = EXPORT_GEN.fetch_add(1, Ordering::SeqCst) + 1;
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(1500));
        if EXPORT_GEN.load(Ordering::SeqCst) != gen || !ENABLED.load(Ordering::SeqCst) {
            return;
        }
        if let (Some(state), Some(root)) = (HOST_STATE.get(), icloud_root()) {
            export_iphone_views(state, &root);
        }
    });
}

/// 立刻打开 iPhone 快捷指令包目录并在后台补全缺失的签名 `.shortcut`。
pub fn open_shortcuts_folder() {
    let Some(root) = icloud_root() else {
        crate::core::services::notify(
            "未启用 iCloud 云盘",
            "请先在「系统设置 → Apple 账户 → iCloud」打开 iCloud 云盘。",
        );
        return;
    };
    let _ = ensure_layout(&root);
    let shortcuts_dir = root.join(SUBDIR_SHORTCUTS);
    let _ = Command::new("open").arg(&shortcuts_dir).spawn();
    std::thread::spawn(move || {
        ensure_iphone_shortcuts(&root);
    });
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn halo_icloud_on_fs_event() {
    if !ENABLED.load(Ordering::SeqCst) {
        return;
    }
    // 合并防抖：高频批量同步或本机写散件产生的连续 FSEvents 只唤醒单条后台工作线程，
    // 彻底避免瞬间起数十条线程排队反复全扫 `vault/items/`。
    FSEVENT_PENDING.store(true, Ordering::SeqCst);
    if FSEVENT_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }
    let spawned = std::thread::Builder::new()
        .name("halo-icloud-fsevent".into())
        .spawn(|| {
            loop {
                FSEVENT_PENDING.store(false, Ordering::SeqCst);
                std::thread::sleep(Duration::from_millis(350));
                if !ENABLED.load(Ordering::SeqCst) {
                    FSEVENT_RUNNING.store(false, Ordering::SeqCst);
                    break;
                }
                if let (Some(state), Some(root)) = (HOST_STATE.get(), icloud_root()) {
                    process_inbox_in_dir(state, &root);
                    pull_vault_changes_in_dir(state, &root);
                }
                if !FSEVENT_PENDING.load(Ordering::SeqCst) {
                    FSEVENT_RUNNING.store(false, Ordering::SeqCst);
                    // 双检避免「最后一次 FSEvent 恰在置 false 之前到达」而漏掉
                    if FSEVENT_PENDING.load(Ordering::SeqCst)
                        && FSEVENT_RUNNING
                            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
                            .is_ok()
                    {
                        continue;
                    }
                    break;
                }
            }
        });
    if spawned.is_err() {
        // 线程没起来就必须复位，否则 FSEVENT_RUNNING 永远为 true、后续事件全部被吞。
        FSEVENT_RUNNING.store(false, Ordering::SeqCst);
        FSEVENT_PENDING.store(false, Ordering::SeqCst);
    }
}

fn start_watcher(root: &Path) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        let inbox = root.join(SUBDIR_INBOX);
        let vault = root.join(SUBDIR_VAULT);
        if let (Ok(c_in), Ok(c_vault)) = (
            CString::new(inbox.to_string_lossy().as_bytes()),
            CString::new(vault.to_string_lossy().as_bytes()),
        ) {
            unsafe {
                halo_icloud_watch_start(c_in.as_ptr(), c_vault.as_ptr());
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = root;
}

fn stop_watcher() {
    #[cfg(target_os = "macos")]
    unsafe {
        halo_icloud_watch_stop();
    }
}

fn trigger_icloud_download(path: &Path) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        if let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) {
            unsafe {
                halo_icloud_start_download(c_path.as_ptr());
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = path;
}

fn hide_in_finder(path: &Path) {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::raw::c_char;
        extern "C" {
            fn halo_icloud_hide_in_finder(path_utf8: *const c_char);
        }
        if let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) {
            unsafe {
                halo_icloud_hide_in_finder(c_path.as_ptr());
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = path;
}

fn ensure_layout(root: &Path) -> std::io::Result<()> {
    fs::create_dir_all(root.join(SUBDIR_VAULT_ITEMS))?;
    fs::create_dir_all(root.join(SUBDIR_VAULT_META))?;
    fs::create_dir_all(root.join(SUBDIR_VAULT_FILES))?;
    fs::create_dir_all(root.join(SUBDIR_VAULT_ICONS))?;
    fs::create_dir_all(root.join(SUBDIR_VAULT_TOMBSTONES))?;
    fs::create_dir_all(root.join(SUBDIR_INBOX))?;
    fs::create_dir_all(root.join(SUBDIR_IMAGES))?;
    fs::create_dir_all(root.join(SUBDIR_SHORTCUTS))?;
    // 隐藏内部散件库 `vault/`，保留原有路径不影响 iCloud 同步与重建，但访达/iPhone 文件 App 里只见清爽的用户目录
    hide_in_finder(&root.join(SUBDIR_VAULT));
    Ok(())
}

fn atomic_write(dest: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let file_name = dest.file_name().and_then(|n| n.to_str()).unwrap_or("data");
    // 唯一临时名：并发写同一目标时不互相踩踏（pid + 单调序号 + 纳秒）。
    let seq = ATOMIC_WRITE_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    let tmp = dest.with_file_name(format!(
        ".{file_name}.{}.{seq}.{nanos}.tmp",
        std::process::id()
    ));
    let result = fs::write(&tmp, bytes).and_then(|_| fs::rename(&tmp, dest));
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// 按毫秒时间戳计算 `YYYY-MM` 月份分桶目录名（纯算术 Gregorian 转换，零额外依赖）。
pub(crate) fn month_bucket_from_ms(ts_ms: i64) -> String {
    let secs = if ts_ms > 0 {
        ts_ms / 1000
    } else {
        now_secs() as i64
    };
    // UTC+8 近似东八区分月即可（仅作文件分桶避免单目录过多文件）
    let days = (secs + 8 * 3600).div_euclid(86_400);
    // Howard Hinnant civil_from_days 算法
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}")
}

fn file_sig(path: &Path) -> Option<(u64, u64)> {
    let meta = fs::metadata(path).ok()?;
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0);
    Some((mtime, meta.len()))
}

fn record_seen_file(path: &Path) {
    if let Some(sig) = file_sig(path) {
        let mut map = SEEN_VAULT_FILES
            .get_or_init(|| Mutex::new(HashMap::new()))
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        map.insert(path.to_path_buf(), sig);
    }
}

fn is_file_already_seen(path: &Path) -> bool {
    let Some(sig) = file_sig(path) else {
        return true;
    };
    let map = SEEN_VAULT_FILES
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    map.get(path) == Some(&sig)
}

// ── 1. 散件写入、元信息、清理（30 天滚动 + 收藏/置顶永久） ────────────────

fn should_keep_in_vault(created_at: i64, pinned: bool, favorite: bool, cutoff_ms: i64) -> bool {
    pinned || favorite || created_at >= cutoff_ms
}

fn write_piece_to_vault(
    root: &Path,
    item: &ClipItem,
    explicit_ocr: Option<String>,
    overwrite: bool,
) -> std::io::Result<bool> {
    if item.hash.is_empty() {
        return Ok(false);
    }
    // 本地加密条目的密文只对本机主密钥有意义，写进 iCloud 既无法跨设备解密、
    // 又把密文散布到云盘：直接跳过（敏感但未加密条目仍按原设计同步）。
    if crate::core::sensitivity::is_encrypted(&item.content) {
        return Ok(false);
    }
    let _io_guard = vault_io_guard();
    let cutoff = now_ms() - VAULT_RETENTION_MS;
    if !should_keep_in_vault(item.created_at, item.pinned, item.favorite, cutoff) {
        return Ok(false);
    }

    let bucket = month_bucket_from_ms(item.created_at);
    let piece_path = root
        .join(SUBDIR_VAULT_ITEMS)
        .join(&bucket)
        .join(format!("{}.json", item.hash));

    // 查找是否已有同 hash 散件（可能在当前月或更早月份分桶）：
    // - overwrite=false（启动补齐等）：已存在即幂等跳过；
    // - overwrite=true（重复复制置顶 / 补写 OCR）：若时间未变且无新 OCR 则零 I/O 跳过；
    //   否则继承原有 `ocr_text` 并清理旧月份分桶里的旧散件，避免同一 hash 跨月残存两份。
    let mut existing_ocr: Option<String> = None;
    let mut stale_bucket_paths: Vec<PathBuf> = Vec::new();
    let target_name = format!("{}.json", item.hash);
    if !overwrite {
        if piece_path.exists() {
            record_seen_file(&piece_path);
            return Ok(false);
        }
    } else if let Ok(months) = fs::read_dir(root.join(SUBDIR_VAULT_ITEMS)) {
        for m in months.flatten() {
            let candidate = m.path().join(&target_name);
            if !candidate.is_file() {
                continue;
            }
            if let Ok(bytes) = fs::read(&candidate) {
                if let Ok(old_piece) = serde_json::from_slice::<VaultPiece>(&bytes) {
                    if candidate == piece_path
                        && old_piece.created_at == item.created_at
                        && explicit_ocr.is_none()
                    {
                        record_seen_file(&piece_path);
                        return Ok(false);
                    }
                    if existing_ocr.is_none() {
                        existing_ocr = old_piece.ocr_text;
                    }
                }
            }
            if candidate != piece_path {
                stale_bucket_paths.push(candidate);
            }
        }
    }

    let payload = match &item.content {
        ClipContent::Text(s) => VaultPayload::Text { value: s.clone() },
        ClipContent::Html(h) => VaultPayload::Html { value: h.clone() },
        ClipContent::Image {
            path,
            width,
            height,
        } => {
            let src = Path::new(path);
            if !src.is_file() {
                return Ok(false);
            }
            let vault_files_dir = root.join(SUBDIR_VAULT_FILES);
            // 若图片本身已经直接落盘在 `vault/files/`（新截图/iPhone 接收/重建后），
            // 直接复用原文件名，零拷贝、不在云盘里制造第二份副本。
            let rel_file = if src.parent() == Some(vault_files_dir.as_path()) {
                match src.file_name().and_then(|n| n.to_str()) {
                    Some(name) if !name.is_empty() && !name.starts_with('.') => name.to_string(),
                    _ => return Ok(false),
                }
            } else {
                let ext = src
                    .extension()
                    .and_then(|e| e.to_str())
                    .unwrap_or("png")
                    .to_lowercase();
                let target_name = format!("{}.{ext}", item.hash);
                let dst_file = vault_files_dir.join(&target_name);
                if !dst_file.exists() {
                    let tmp = dst_file.with_file_name(format!(".{target_name}.tmp"));
                    if fs::copy(src, &tmp).is_ok() {
                        let _ = fs::rename(&tmp, &dst_file);
                    }
                }
                if !dst_file.is_file() {
                    return Ok(false);
                }
                target_name
            };
            VaultPayload::Image {
                file: rel_file,
                width: *width,
                height: *height,
            }
        }
        ClipContent::Files(paths) => VaultPayload::Files {
            paths: paths.clone(),
        },
    };

    // 顺手同步来源 App 小图标到 `vault/icons/`（每款 App 仅 ~3 KB），换机/重建不丢图标
    let icon_file = item.source_app_icon.as_deref().and_then(|icon_path| {
        let p = Path::new(icon_path);
        let fname = p.file_name()?.to_str()?.to_string();
        if fname.is_empty() || fname.starts_with('.') {
            return None;
        }
        let vault_icon = root.join(SUBDIR_VAULT_ICONS).join(&fname);
        if !vault_icon.is_file() && p.is_file() {
            let _ = fs::create_dir_all(root.join(SUBDIR_VAULT_ICONS));
            let tmp = vault_icon.with_file_name(format!(".{fname}.tmp"));
            if fs::copy(p, &tmp).is_ok() {
                let _ = fs::rename(&tmp, &vault_icon);
            }
        }
        Some(fname)
    });

    let ocr_text = explicit_ocr
        .or_else(|| {
            if item.content_type == ContentType::Image {
                let trimmed = item.preview.trim();
                if !trimmed.is_empty() && !trimmed.starts_with("🖼") {
                    return Some(trimmed.to_string());
                }
            }
            None
        })
        .or(existing_ocr);

    // 若以前删过同一 hash 又重新复制，顺手清掉旧墓碑。
    let tomb_path = root
        .join(SUBDIR_VAULT_TOMBSTONES)
        .join(format!("{}.del", item.hash));
    if tomb_path.exists() {
        let _ = fs::remove_file(&tomb_path);
    }

    let piece = VaultPiece {
        version: 1,
        hash: item.hash.clone(),
        payload,
        source_app: item.source_app.clone(),
        icon_file,
        ocr_text,
        created_at: item.created_at,
        pinned: item.pinned,
        favorite: item.favorite,
        sensitive: item.sensitive,
        tag: item.tag.clone(),
    };
    let bytes = serde_json::to_vec(&piece).map_err(std::io::Error::other)?;
    atomic_write(&piece_path, &bytes)?;
    for stale in stale_bucket_paths {
        let _ = fs::remove_file(stale);
    }
    record_seen_file(&piece_path);
    Ok(true)
}

fn write_meta_to_vault(root: &Path, meta: &VaultMeta) -> std::io::Result<()> {
    let _io_guard = vault_io_guard();
    let path = root
        .join(SUBDIR_VAULT_META)
        .join(format!("{}.json", meta.hash));
    let bytes = serde_json::to_vec(meta).map_err(std::io::Error::other)?;
    atomic_write(&path, &bytes)?;
    record_seen_file(&path);
    Ok(())
}

fn remove_piece_files_for_hash_unlocked(root: &Path, hash: &str) {
    let items_dir = root.join(SUBDIR_VAULT_ITEMS);
    let target_name = format!("{hash}.json");
    if let Ok(months) = fs::read_dir(&items_dir) {
        for m in months.flatten() {
            let candidate = m.path().join(&target_name);
            if candidate.exists() {
                let _ = fs::remove_file(&candidate);
            }
        }
    }
    let meta_path = root.join(SUBDIR_VAULT_META).join(&target_name);
    if meta_path.exists() {
        let _ = fs::remove_file(&meta_path);
    }
}

fn list_vault_item_files(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let items_dir = root.join(SUBDIR_VAULT_ITEMS);
    let Ok(months) = fs::read_dir(&items_dir) else {
        return out;
    };
    for m in months.flatten() {
        let mpath = m.path();
        if !mpath.is_dir() {
            continue;
        }
        let Ok(files) = fs::read_dir(&mpath) else {
            continue;
        };
        for f in files.flatten() {
            let p = f.path();
            let name = f.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') && name.ends_with(".icloud") {
                trigger_icloud_download(&p);
                continue;
            }
            if !name.starts_with('.') && name.ends_with(".json") && p.is_file() {
                out.push(p);
            }
        }
    }
    out
}

fn read_vault_metas(root: &Path) -> HashMap<String, VaultMeta> {
    let mut map = HashMap::new();
    let dir = root.join(SUBDIR_VAULT_META);
    let Ok(entries) = fs::read_dir(&dir) else {
        return map;
    };
    for e in entries.flatten() {
        let p = e.path();
        let name = e.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') && name.ends_with(".icloud") {
            trigger_icloud_download(&p);
            continue;
        }
        if name.starts_with('.') || !name.ends_with(".json") {
            continue;
        }
        if let Ok(bytes) = fs::read(&p) {
            if let Ok(meta) = serde_json::from_slice::<VaultMeta>(&bytes) {
                map.insert(meta.hash.clone(), meta);
            }
        }
    }
    map
}

fn read_vault_tombstones(root: &Path) -> HashMap<String, i64> {
    let mut map = HashMap::new();
    let dir = root.join(SUBDIR_VAULT_TOMBSTONES);
    let Ok(entries) = fs::read_dir(&dir) else {
        return map;
    };
    for e in entries.flatten() {
        let p = e.path();
        let name = e.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') && name.ends_with(".icloud") {
            trigger_icloud_download(&p);
            continue;
        }
        if name.starts_with('.') || !name.ends_with(".del") {
            continue;
        }
        let hash = name.trim_end_matches(".del").to_string();
        if let Ok(raw) = fs::read_to_string(&p) {
            if let Ok(ts) = raw.trim().parse::<i64>() {
                map.insert(hash, ts);
            }
        }
    }
    map
}

/// 启动补齐：把本机近 30 天内记录 + 全部收藏/置顶记录写成不可变散件（幂等跳过已存在散件）。
fn backfill_vault_from_local(state: &AppState, root: &Path) {
    let Ok(all) = state.history.all() else {
        return;
    };
    let cutoff = now_ms() - VAULT_RETENTION_MS;
    let mut written = 0usize;
    for item in all {
        if !should_keep_in_vault(item.created_at, item.pinned, item.favorite, cutoff) {
            continue;
        }
        let ocr = if item.content_type == ContentType::Image {
            state.history.get_search_text(item.id).ok().flatten()
        } else {
            None
        };
        if matches!(write_piece_to_vault(root, &item, ocr, false), Ok(true)) {
            written += 1;
        }
    }
    if written > 0 {
        tracing::info!(written, "已将本机近 30 天及收藏记录同步为 iCloud 散件");
    }
}

/// 将本地 SQLite 中仍指向 `~/.halo/data/files/` 的图片条目无缝改指到 `iCloud/Halo/vault/files/`，
/// 改指成功后清理不再被引用的本机重复图片文件，实现本机零双份存图。
fn migrate_local_image_rows_to_vault(state: &AppState, root: &Path) {
    let local_files_dir = crate::storage::files_dir();
    let vault_files_dir = root.join(SUBDIR_VAULT_FILES);
    let Ok(all) = state.history.all() else {
        return;
    };

    // 预构建 hash -> vault 文件名索引，便于准确找到已有散件对应的云盘原图
    let mut hash_to_file: HashMap<String, String> = HashMap::new();
    for path in list_vault_item_files(root) {
        if let Ok(bytes) = fs::read(&path) {
            if let Ok(piece) = serde_json::from_slice::<VaultPiece>(&bytes) {
                if let VaultPayload::Image { file, .. } = piece.payload {
                    hash_to_file.insert(piece.hash, file);
                }
            }
        }
    }

    let mut migrated = 0usize;
    for item in all {
        let ClipContent::Image {
            path,
            width,
            height,
        } = &item.content
        else {
            continue;
        };
        let p = Path::new(path);
        if !p.starts_with(&local_files_dir) {
            continue;
        }
        let Some(vault_name) = hash_to_file.get(&item.hash) else {
            continue;
        };
        let vault_path = vault_files_dir.join(vault_name);
        if !vault_path.is_file() {
            continue;
        }
        let vault_str = vault_path.to_string_lossy().into_owned();
        if state
            .history
            .update_image_path(item.id, &vault_str, *width, *height)
            .unwrap_or(false)
        {
            migrated += 1;
        }
    }

    if migrated > 0 {
        let removed = state.history.prune_orphan_images();
        state.sync_recent_media_bridge();
        tracing::info!(
            migrated,
            removed,
            "已将本机旧图片记录改指为 iCloud 原图并清理本机重复存图"
        );
    }
}

/// 定期滚动清理超过 30 天的普通散件（收藏/置顶永久保留）及无引用孤儿图片文件；
/// 若传入 `state`，同步从本地 SQLite 索引移除对应过期条目，避免图片原图过期后留下破损缩略图行。
pub(crate) fn prune_expired_vault(state: Option<&AppState>, root: &Path, force: bool) {
    let _io_guard = vault_io_guard();
    let now_s = now_secs();
    let last = LAST_PRUNE_SECS.load(Ordering::Relaxed);
    if !force && now_s.saturating_sub(last) < PRUNE_INTERVAL_SECS {
        return;
    }
    LAST_PRUNE_SECS.store(now_s, Ordering::Relaxed);

    let cutoff_ms = now_ms() - VAULT_RETENTION_MS;
    let tomb_cutoff_ms = now_ms() - TOMBSTONE_RETENTION_MS;
    let metas = read_vault_metas(root);
    let mut removed_items = 0usize;
    let mut expired_hashes: Vec<String> = Vec::new();

    for path in list_vault_item_files(root) {
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        let Ok(piece) = serde_json::from_slice::<VaultPiece>(&bytes) else {
            continue;
        };
        if !is_safe_vault_hash(&piece.hash) {
            tracing::warn!(hash = %piece.hash, "跳过包含非法字符的 iCloud 散件 hash");
            continue;
        }
        let (pinned, favorite) = metas
            .get(&piece.hash)
            .map(|m| (m.pinned, m.favorite))
            .unwrap_or((piece.pinned, piece.favorite));

        if !should_keep_in_vault(piece.created_at, pinned, favorite, cutoff_ms) {
            let _ = fs::remove_file(&path);
            let meta_path = root
                .join(SUBDIR_VAULT_META)
                .join(format!("{}.json", piece.hash));
            let _ = fs::remove_file(&meta_path);
            expired_hashes.push(piece.hash);
            removed_items += 1;
        }
    }

    if let Some(st) = state {
        let mut local_removed = 0usize;
        for h in &expired_hashes {
            if st.history.delete_expired_by_hash(h).unwrap_or(false) {
                local_removed += 1;
            }
        }
        if local_removed > 0 {
            st.sync_recent_media_bridge();
            use tauri::Emitter;
            let _ = st.app.emit(crate::events::HISTORY_DELETED, ());
        }
    }

    // 清理空月份目录
    if let Ok(months) = fs::read_dir(root.join(SUBDIR_VAULT_ITEMS)) {
        for m in months.flatten() {
            let p = m.path();
            if p.is_dir()
                && fs::read_dir(&p)
                    .map(|mut it| it.next().is_none())
                    .unwrap_or(false)
            {
                let _ = fs::remove_dir(&p);
            }
        }
    }

    // 清理 35 天前的旧墓碑
    if let Ok(entries) = fs::read_dir(root.join(SUBDIR_VAULT_TOMBSTONES)) {
        for e in entries.flatten() {
            let p = e.path();
            if p.extension().and_then(|x| x.to_str()) != Some("del") {
                continue;
            }
            if let Ok(raw) = fs::read_to_string(&p) {
                if let Ok(ts) = raw.trim().parse::<i64>() {
                    if ts < tomb_cutoff_ms {
                        let _ = fs::remove_file(&p);
                    }
                }
            }
        }
    }

    let removed_files = prune_orphan_vault_files(root, false);
    if removed_items > 0 || removed_files > 0 {
        tracing::info!(
            removed_items,
            removed_files,
            "已滚动清理超过 {VAULT_RETENTION_DAYS} 天的 iCloud 普通散件与孤儿图"
        );
    }
}

/// 校验来自 iCloud JSON 的单段文件名：严禁 `/`、`\`、`..`、隐藏前缀 `.` 与控制字符。
fn is_safe_vault_filename(name: &str) -> bool {
    if name.is_empty()
        || name.len() > 255
        || name.starts_with('.')
        || name.contains('/')
        || name.contains('\\')
        || name.chars().any(|c| c.is_control())
    {
        return false;
    }
    let mut comps = Path::new(name).components();
    matches!(comps.next(), Some(std::path::Component::Normal(_))) && comps.next().is_none()
}

/// 校验散件 hash：只允许 ASCII 字母、数字、`-` 与 `_`，杜绝任何路径穿越。
fn is_safe_vault_hash(hash: &str) -> bool {
    !hash.is_empty()
        && hash.len() <= 128
        && hash
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn prune_orphan_vault_files(root: &Path, ignore_grace_window: bool) -> usize {
    // 若存在尚未下载完成的 `.json.icloud` 占位或损坏无法解析的散件，绝不能误判 `vault/files/` 为孤儿图并跨设备删除！
    let mut has_pending_or_unreadable_pieces = false;
    let mut referenced = HashSet::new();
    let items_dir = root.join(SUBDIR_VAULT_ITEMS);
    if let Ok(months) = fs::read_dir(&items_dir) {
        for m in months.flatten() {
            let mp = m.path();
            if !mp.is_dir() {
                continue;
            }
            if let Ok(entries) = fs::read_dir(&mp) {
                for e in entries.flatten() {
                    let name = e.file_name().to_string_lossy().into_owned();
                    if name.starts_with('.') && name.ends_with(".icloud") {
                        has_pending_or_unreadable_pieces = true;
                        trigger_icloud_download(&e.path());
                    }
                }
            }
        }
    }
    for path in list_vault_item_files(root) {
        match fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<VaultPiece>(&bytes).ok())
        {
            Some(piece) => {
                if let VaultPayload::Image { file, .. } = piece.payload {
                    if is_safe_vault_filename(&file) {
                        referenced.insert(file);
                    }
                }
            }
            None => {
                has_pending_or_unreadable_pieces = true;
            }
        }
    }
    if has_pending_or_unreadable_pieces {
        tracing::info!("检测到未下载完成的 iCloud 散件占位，跳过本次孤儿原图清理以防误删有效图片");
        return 0;
    }
    let now_s = now_secs();
    let mut removed = 0usize;
    let files_dir = root.join(SUBDIR_VAULT_FILES);
    if let Ok(entries) = fs::read_dir(&files_dir) {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            if referenced.contains(&name) {
                continue;
            }
            let p = e.path();
            if !ignore_grace_window {
                let mtime = fs::metadata(&p)
                    .ok()
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_secs())
                    .unwrap_or(now_s);
                if now_s.saturating_sub(mtime) < VAULT_FILE_GRACE_SECS {
                    continue;
                }
            }
            if fs::remove_file(&p).is_ok() {
                removed += 1;
            }
        }
    }
    removed
}

// ── 2. 散件入库 / 增量拉取 / 全量重建本地 SQLite 索引 ──────────────────────

fn resolve_icon_for_piece(root: &Path, icon_file: Option<&str>) -> Option<String> {
    let fname = icon_file.filter(|s| is_safe_vault_filename(s))?;
    let local_dir = crate::storage::icons_dir();
    let local_path = local_dir.join(fname);
    if local_path.is_file() {
        return Some(local_path.to_string_lossy().into_owned());
    }
    let vault_icon = root.join(SUBDIR_VAULT_ICONS).join(fname);
    if vault_icon.is_file() {
        let _ = fs::create_dir_all(&local_dir);
        let tmp = local_path.with_file_name(format!(".{fname}.{}.tmp", std::process::id()));
        if fs::copy(&vault_icon, &tmp).is_ok() && fs::rename(&tmp, &local_path).is_ok() {
            return Some(local_path.to_string_lossy().into_owned());
        }
        let _ = fs::remove_file(&tmp);
        return Some(vault_icon.to_string_lossy().into_owned());
    }
    None
}

fn vault_piece_to_clip(
    root: &Path,
    piece: &VaultPiece,
    meta: Option<&VaultMeta>,
) -> Option<(ClipItem, bool, Option<String>)> {
    if !is_safe_vault_hash(&piece.hash) {
        return None;
    }
    let pinned = meta.map(|m| m.pinned).unwrap_or(piece.pinned);
    let favorite = meta.map(|m| m.favorite).unwrap_or(piece.favorite);
    let tag = meta
        .map(|m| m.tag.clone())
        .unwrap_or_else(|| piece.tag.clone());

    let (content, is_img) = match &piece.payload {
        VaultPayload::Text { value } => (ClipContent::Text(value.clone()), false),
        VaultPayload::Html { value } => (ClipContent::Html(value.clone()), false),
        VaultPayload::Files { paths } => (ClipContent::Files(paths.clone()), false),
        VaultPayload::Image {
            file,
            width,
            height,
        } => {
            if !is_safe_vault_filename(file) {
                tracing::warn!(file, "拒绝包含非法路径片段的 iCloud 图片散件");
                return None;
            }
            let vault_file = root.join(SUBDIR_VAULT_FILES).join(file);
            if !vault_file.is_file() {
                // 可能是尚未下载的 .icloud 占位，尝试拉起下载
                let placeholder = root
                    .join(SUBDIR_VAULT_FILES)
                    .join(format!(".{file}.icloud"));
                if placeholder.exists() {
                    trigger_icloud_download(&placeholder);
                }
                return None;
            }
            // 直接引用 `iCloud 云盘/Halo/vault/files/<file>` 原图，本机 `~/.halo/data/files/` 零重复拷贝。
            (
                ClipContent::Image {
                    path: vault_file.to_string_lossy().into_owned(),
                    width: *width,
                    height: *height,
                },
                true,
            )
        }
    };

    let ocr_text = piece
        .ocr_text
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let preview = if is_img {
        if let Some(ref ocr) = ocr_text {
            let collapsed = ocr.replace(['\n', '\r', '\t'], " ");
            let mut chars = collapsed.chars();
            let head: String = chars.by_ref().take(200).collect();
            if chars.next().is_some() {
                format!("{head}…")
            } else {
                head
            }
        } else {
            content.preview(200)
        }
    } else {
        content.preview(200)
    };

    let source_app_icon = resolve_icon_for_piece(root, piece.icon_file.as_deref());

    let clip = ClipItem {
        id: 0,
        content_type: content.content_type(),
        preview,
        size_bytes: content.size_bytes(),
        content,
        source_app: piece.source_app.clone(),
        source_app_icon,
        tag,
        created_at: piece.created_at,
        last_used_at: piece.created_at,
        pinned,
        favorite,
        sensitive: piece.sensitive,
        hash: piece.hash.clone(),
        sync_state: SyncState::Synced,
    };
    Some((clip, is_img, ocr_text))
}

/// 增量拉取 iCloud 散件库里的外部变更（由 FSEvents 驱动，跳过本机刚写过的文件）。
fn pull_vault_changes_in_dir(state: &AppState, root: &Path) {
    let _guard = VAULT_SYNC_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());

    // 1. 先处理新墓碑
    let tomb_dir = root.join(SUBDIR_VAULT_TOMBSTONES);
    let mut tombstones_applied = 0usize;
    if let Ok(entries) = fs::read_dir(&tomb_dir) {
        for e in entries.flatten() {
            let p = e.path();
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') && name.ends_with(".icloud") {
                trigger_icloud_download(&p);
                continue;
            }
            if name.starts_with('.') || !name.ends_with(".del") || is_file_already_seen(&p) {
                continue;
            }
            let hash = name.trim_end_matches(".del");
            if let Ok(raw) = fs::read_to_string(&p) {
                if let Ok(ts) = raw.trim().parse::<i64>() {
                    if state.history.apply_remote_delete(hash, ts).unwrap_or(false) {
                        tombstones_applied += 1;
                    }
                    record_seen_file(&p);
                }
            }
        }
    }

    // 2. 处理新增散件
    let metas = read_vault_metas(root);
    let mut inserted = 0usize;
    let mut had_image = false;
    for path in list_vault_item_files(root) {
        if is_file_already_seen(&path) {
            continue;
        }
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        let Ok(piece) = serde_json::from_slice::<VaultPiece>(&bytes) else {
            continue;
        };
        if state.history.exists_hash(&piece.hash).unwrap_or(true) {
            record_seen_file(&path);
            continue;
        }
        if state
            .history
            .tombstoned_after(&piece.hash, piece.created_at)
            .unwrap_or(false)
        {
            record_seen_file(&path);
            continue;
        }
        if let Some((clip, is_img, ocr_text)) =
            vault_piece_to_clip(root, &piece, metas.get(&piece.hash))
        {
            if let Ok(new_id) = state.history.insert_with_time(clip, piece.created_at) {
                if let Some(ref ocr) = ocr_text {
                    let _ = state.history.update_image_ocr_text(new_id, ocr);
                }
                record_seen_file(&path);
                inserted += 1;
                if is_img {
                    had_image = true;
                }
            }
        }
    }

    // 3. 处理变更的 meta 文件（收藏/置顶/标签跨 Mac 同步）
    let meta_dir = root.join(SUBDIR_VAULT_META);
    let mut meta_updated = 0usize;
    if let Ok(entries) = fs::read_dir(&meta_dir) {
        for e in entries.flatten() {
            let p = e.path();
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') && name.ends_with(".icloud") {
                trigger_icloud_download(&p);
                continue;
            }
            if name.starts_with('.') || !name.ends_with(".json") || is_file_already_seen(&p) {
                continue;
            }
            if let Ok(bytes) = fs::read(&p) {
                if let Ok(meta) = serde_json::from_slice::<VaultMeta>(&bytes) {
                    if state
                        .history
                        .sync_meta_by_hash(
                            &meta.hash,
                            meta.pinned,
                            meta.favorite,
                            meta.tag.as_deref(),
                        )
                        .unwrap_or(false)
                    {
                        meta_updated += 1;
                    }
                    record_seen_file(&p);
                }
            }
        }
    }

    // 4. 处理另一台 Mac 变更的 `vault/config.json`（只落本地库不回写云盘，杜绝写回死循环）
    let cfg_path = root.join(FILE_VAULT_CONFIG);
    if cfg_path.is_file() && !is_file_already_seen(&cfg_path) {
        record_seen_file(&cfg_path);
        if let Ok(bytes) = fs::read(&cfg_path) {
            if let Ok(mut remote_cfg) =
                serde_json::from_slice::<crate::config::settings::Config>(&bytes)
            {
                remote_cfg.migrate();
                // 保持本机当前的 iCloud 开关态，避免对端短暂关开关把本机一起停掉
                let local_cfg = state.config.get();
                remote_cfg.icloud_sync_enabled = local_cfg.icloud_sync_enabled;
                if serde_json::to_string(&remote_cfg).ok() != serde_json::to_string(&local_cfg).ok()
                {
                    if let Ok(saved) = state.config.save_local_only(remote_cfg) {
                        // 本函数跑在后台线程：托盘/窗口/主题等 UI 更新必须回主线程执行。
                        let state_clone = state.clone();
                        let _ = state.app.run_on_main_thread(move || {
                            let state = &state_clone;
                            let _ = state.hotkey.apply_with_report(&saved);
                            crate::window::apply_tray_visibility(
                                &state.app,
                                saved.statusbar.enabled,
                            );
                            crate::refresh_tray_screenshot_label(&saved.hotkeys.screenshot);
                            crate::core::statusbar::tray::request_refresh();
                            crate::core::snap::apply_config(
                                saved.snap_island_enabled,
                                saved.snap_gap,
                            );
                            crate::core::snap::apply_notch_shelf(saved.notch_shelf_enabled);
                            crate::core::snap::apply_selection_bar(
                                saved.selection_bar_enabled,
                                &saved.selection_ai_target,
                            );
                            crate::window::sync_theme(&state.app, &saved.theme);
                            crate::commands::write_settings_bridge(state);
                            use tauri::Emitter;
                            let _ = state.app.emit(crate::events::CONFIG_CHANGED, &saved);
                        });
                        tracing::info!("已从 iCloud 散件库热同步远端配置更新");
                    }
                }
            }
        }
    }

    if inserted > 0 || tombstones_applied > 0 || meta_updated > 0 {
        if had_image || tombstones_applied > 0 {
            state.sync_recent_media_bridge();
        }
        use tauri::Emitter;
        let _ = state.app.emit(crate::events::HISTORY_DELETED, ());
        tracing::info!(
            inserted,
            tombstones_applied,
            meta_updated,
            "已从 iCloud 散件库增量同步到本地索引"
        );
    }
}

/// 彻底清空本地 SQLite 索引表，并从 iCloud `vault/` 散件 100% 完整重建！
pub fn rebuild_index_from_dir(state: &AppState, root: &Path) -> RebuildReport {
    let _guard = VAULT_SYNC_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());

    let tombstones = read_vault_tombstones(root);
    let metas = read_vault_metas(root);
    let mut pieces: Vec<(VaultPiece, PathBuf)> = Vec::new();
    for path in list_vault_item_files(root) {
        if let Ok(bytes) = fs::read(&path) {
            if let Ok(piece) = serde_json::from_slice::<VaultPiece>(&bytes) {
                pieces.push((piece, path));
            }
        }
    }
    // 按时间从旧到新插入，保证 SQLite rowid 与时间顺序一致
    pieces.sort_by_key(|(p, _)| p.created_at);

    let _ = state.history.reset_index_for_rebuild();

    let mut restored = 0usize;
    let mut images = 0usize;
    for (piece, path) in &pieces {
        if let Some(&del_at) = tombstones.get(&piece.hash) {
            if del_at >= piece.created_at {
                record_seen_file(path);
                continue;
            }
        }
        // 图片原图可能还是 `.icloud` 占位：转换失败时不要记 seen，下载完成后增量同步会再处理。
        if let Some((clip, is_img, ocr_text)) =
            vault_piece_to_clip(root, piece, metas.get(&piece.hash))
        {
            record_seen_file(path);
            if let Ok(new_id) = state.history.insert_with_time(clip, piece.created_at) {
                if let Some(ref ocr) = ocr_text {
                    let _ = state.history.update_image_ocr_text(new_id, ocr);
                }
                restored += 1;
                if is_img {
                    images += 1;
                }
            }
        }
    }

    for (hash, ts) in &tombstones {
        state.history.record_tombstone_only(hash, *ts);
    }

    state.history.checkpoint_wal();
    state.sync_recent_media_bridge();
    use tauri::Emitter;
    let _ = state.app.emit(crate::events::HISTORY_DELETED, ());
    tracing::info!(
        restored,
        images,
        tombstones = tombstones.len(),
        "已从 iCloud 散件库全量重建本地 SQLite 索引"
    );
    RebuildReport {
        restored,
        images,
        tombstones: tombstones.len(),
    }
}

// ── 3. iPhone 友好视图导出（最近文本.json + 收藏夹.md + 最近图片/） ─────────

fn extract_export_text(item: &ClipItem) -> Option<String> {
    // `最近文本.json` / `收藏夹.md` 是明文视图：敏感条目与本机加密密文都不导出。
    if item.sensitive || crate::core::sensitivity::is_encrypted(&item.content) {
        return None;
    }
    let text = match &item.content {
        ClipContent::Text(s) => s.clone(),
        ClipContent::Html(h) => ClipContent::Html(h.clone()).search_text(),
        _ => return None,
    };
    if text.trim().is_empty() {
        return None;
    }
    Some(text)
}

fn export_iphone_views(state: &AppState, root: &Path) {
    if ensure_layout(root).is_err() {
        return;
    }
    export_texts_and_favorites(state, root);
    export_recent_images(state, root);
}

fn export_texts_and_favorites(state: &AppState, root: &Path) {
    let recent = state
        .history
        .query(HistoryQuery {
            limit: 80,
            ..Default::default()
        })
        .unwrap_or_default();
    let favorites = state
        .history
        .query(HistoryQuery {
            favorite_only: true,
            limit: 100,
            ..Default::default()
        })
        .unwrap_or_default();
    let pinned = state
        .history
        .query(HistoryQuery {
            pinned_only: true,
            limit: 50,
            ..Default::default()
        })
        .unwrap_or_default();

    let mut seen_recent = HashSet::new();
    let mut shortcut_items: Vec<String> = Vec::with_capacity(MAX_RECENT_TEXTS);
    let mut rich_entries: Vec<serde_json::Value> = Vec::with_capacity(MAX_RECENT_TEXTS);

    for item in &recent {
        if shortcut_items.len() >= MAX_RECENT_TEXTS {
            break;
        }
        let Some(text) = extract_export_text(item) else {
            continue;
        };
        if !seen_recent.insert(item.hash.clone()) {
            continue;
        }
        shortcut_items.push(text.clone());
        rich_entries.push(serde_json::json!({
            "id": item.id,
            "preview": item.preview,
            "text": text,
            "source": item.source_app.as_deref().unwrap_or("Mac"),
            "favorite": item.favorite,
            "pinned": item.pinned,
            "created_at": item.created_at,
        }));
    }

    let doc = serde_json::json!({
        "updated_at": now_secs(),
        "items": shortcut_items,
        "entries": rich_entries,
    });
    if let Ok(bytes) = serde_json::to_vec_pretty(&doc) {
        let recent_path = root.join(FILE_RECENT_TEXTS);
        if atomic_write(&recent_path, &bytes).is_ok() {
            // 供 iPhone「取 Mac 剪贴板」快捷指令机读，在访达隐藏避免干扰用户视线
            hide_in_finder(&recent_path);
        }
    }

    let mut seen_fav = HashSet::new();
    let mut fav_list: Vec<(&ClipItem, String)> = Vec::new();
    for item in pinned.iter().chain(favorites.iter()) {
        if let Some(text) = extract_export_text(item) {
            if seen_fav.insert(item.hash.clone()) {
                fav_list.push((item, text));
            }
        }
    }
    let md = format_favorites_markdown(&fav_list);
    let _ = atomic_write(&root.join(FILE_FAVORITES_MD), md.as_bytes());
}

pub(crate) fn format_favorites_markdown(items: &[(&ClipItem, String)]) -> String {
    let mut out = String::from("# Halo 剪贴板收藏与置顶\n\n");
    if items.is_empty() {
        out.push_str("暂无收藏或置顶的文本条目。在 Mac 上右键任意剪贴板记录点「收藏」或「置顶」即可自动永久保留并同步到这里。\n");
        return out;
    }
    for (idx, (item, text)) in items.iter().enumerate() {
        let badge = if item.pinned && item.favorite {
            "置顶 · 收藏"
        } else if item.pinned {
            "置顶"
        } else {
            "收藏"
        };
        let src = item.source_app.as_deref().unwrap_or("Mac");
        out.push_str(&format!("## {}. [{}] {}\n\n", idx + 1, badge, src));
        out.push_str(text.trim());
        out.push_str("\n\n---\n\n");
    }
    out
}

fn export_recent_images(state: &AppState, root: &Path) {
    let img_dir = root.join(SUBDIR_IMAGES);
    let recent_imgs = state
        .history
        .query(HistoryQuery {
            content_type: Some(ContentType::Image),
            limit: 30,
            ..Default::default()
        })
        .unwrap_or_default();

    let mut desired: Vec<(String, PathBuf, String)> = Vec::new();
    let mut seen_hash = HashSet::new();

    for item in recent_imgs {
        if desired.len() >= MAX_RECENT_IMAGES {
            break;
        }
        if !seen_hash.insert(item.hash.clone()) {
            continue;
        }
        if let ClipContent::Image { path, .. } = item.content {
            let src = PathBuf::from(&path);
            if !src.is_file() {
                continue;
            }
            let ext = src
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("png")
                .to_lowercase();
            let short_hash: String = item.hash.chars().take(8).collect();
            let fname = format!("clip_{}_{}.{}", item.id, short_hash, ext);
            desired.push((fname, src, item.hash));
        }
    }

    let keep_names: HashSet<&str> = desired.iter().map(|(f, _, _)| f.as_str()).collect();

    for (fname, src, _) in &desired {
        let dst = img_dir.join(fname);
        if !dst.exists() {
            let tmp = img_dir.join(format!(".{fname}.tmp"));
            if fs::copy(src, &tmp).is_ok() {
                let _ = fs::rename(&tmp, &dst);
            }
        }
    }

    if let Ok(entries) = fs::read_dir(&img_dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with("clip_") && !keep_names.contains(name.as_str()) {
                let _ = fs::remove_file(entry.path());
            }
        }
    }

    let latest_dst = img_dir.join(FILE_LATEST_SHOT);
    let mut guard = LATEST_SHOT_HASH
        .get_or_init(|| Mutex::new(String::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if let Some((_, latest_src, latest_hash)) = desired.first() {
        if *guard != *latest_hash || !latest_dst.exists() {
            let tmp = img_dir.join(".latest.tmp");
            if fs::copy(latest_src, &tmp).is_ok() && fs::rename(&tmp, &latest_dst).is_ok() {
                *guard = latest_hash.clone();
            }
        }
    } else {
        // 历史图片全部清空或删光时，同步清除残留的 `最新截图.png`
        if latest_dst.exists() {
            let _ = fs::remove_file(&latest_dst);
        }
        guard.clear();
    }
}

// ── 4. iPhone → Mac 收件箱接力 ────────────────────────────────────────────

pub(crate) enum InboxPayload {
    Text { text: String, pin: bool },
    Image(PathBuf),
    File(PathBuf),
}

pub(crate) fn extract_webloc_url(raw: &str) -> Option<String> {
    let key_idx = raw.find("<key>URL</key>")?;
    let after = &raw[key_idx..];
    let start = after.find("<string>")? + "<string>".len();
    let end = after[start..].find("</string>")?;
    let url = after[start..start + end].trim();
    (!url.is_empty()).then(|| url.to_string())
}

pub(crate) fn extract_ini_url(raw: &str) -> Option<String> {
    for line in raw.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed
            .strip_prefix("URL=")
            .or_else(|| trimmed.strip_prefix("url="))
        {
            let u = rest.trim();
            if !u.is_empty() {
                return Some(u.to_string());
            }
        }
    }
    None
}

pub(crate) fn classify_inbox_file(path: &Path) -> Option<InboxPayload> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_lowercase();

    let is_img = matches!(
        ext.as_str(),
        "png" | "jpg" | "jpeg" | "webp" | "gif" | "bmp" | "tiff" | "tif" | "heic"
    );
    if is_img {
        return Some(InboxPayload::Image(path.to_path_buf()));
    }

    let meta_len = fs::metadata(path).map(|m| m.len()).unwrap_or(0);
    let is_text_ext = matches!(ext.as_str(), "txt" | "md" | "url" | "webloc" | "json");
    if is_text_ext && meta_len > 0 && meta_len <= MAX_INBOX_TEXT_BYTES {
        if let Ok(raw) = fs::read_to_string(path) {
            if ext == "webloc" {
                if let Some(u) = extract_webloc_url(&raw) {
                    return Some(InboxPayload::Text {
                        text: u,
                        pin: false,
                    });
                }
            } else if ext == "url" {
                if let Some(u) = extract_ini_url(&raw) {
                    return Some(InboxPayload::Text {
                        text: u,
                        pin: false,
                    });
                }
            } else if ext == "json" {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                    if let Some(t) = v.get("text").and_then(|x| x.as_str()) {
                        let pin = v.get("pin").and_then(|x| x.as_bool()).unwrap_or(false);
                        let trimmed = t.trim();
                        if !trimmed.is_empty() {
                            return Some(InboxPayload::Text {
                                text: trimmed.to_string(),
                                pin,
                            });
                        }
                    }
                }
                return Some(InboxPayload::File(path.to_path_buf()));
            } else {
                let trimmed = raw.trim();
                if !trimmed.is_empty() {
                    return Some(InboxPayload::Text {
                        text: trimmed.to_string(),
                        pin: false,
                    });
                }
            }
        }
    }

    Some(InboxPayload::File(path.to_path_buf()))
}

fn is_file_stable(path: &Path) -> bool {
    let Ok(m1) = fs::metadata(path) else {
        return false;
    };
    let s1 = m1.len();
    std::thread::sleep(Duration::from_millis(160));
    let Ok(m2) = fs::metadata(path) else {
        return false;
    };
    m2.len() == s1 && s1 > 0
}

pub fn process_inbox_in_dir(state: &AppState, root: &Path) {
    let _guard = INBOX_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());

    let inbox = root.join(SUBDIR_INBOX);
    let Ok(entries) = fs::read_dir(&inbox) else {
        return;
    };

    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') && name.ends_with(".icloud") {
            trigger_icloud_download(&path);
            continue;
        }
        if name.starts_with('.') || name.ends_with(".tmp") || path.is_dir() {
            continue;
        }
        if !is_file_stable(&path) {
            continue;
        }

        let Some(payload) = classify_inbox_file(&path) else {
            continue;
        };

        match payload {
            InboxPayload::Text { text, pin } => {
                let saved = state.capture_clip_event(ClipEvent {
                    content: ClipContent::Text(text.clone()),
                    source_app: Some("iPhone".to_string()),
                    remote: true,
                });
                let sensitive = saved.as_ref().map(|s| s.sensitive).unwrap_or(false);
                let _ = fs::remove_file(&path);
                if sensitive {
                    // 疑似密码/密钥：只入（加密）历史，不放进系统剪贴板，也不在通知横幅里露明文。
                    crate::core::services::notify(
                        "收到来自 iPhone 的敏感文本",
                        "已存入历史（未放入剪贴板）",
                    );
                    tracing::info!("已接收 iCloud 收件箱敏感文本");
                    continue;
                }
                let preview: String = text.chars().take(42).collect();
                let _ = state.paste.copy_plain_text(&text);
                if pin {
                    let app_clone = state.app.clone();
                    let text_clone = text.clone();
                    let _ = state.app.run_on_main_thread(move || {
                        let _ = crate::window::open_pin_text_window(
                            &app_clone,
                            0,
                            text_clone,
                            Some("iPhone".to_string()),
                        );
                    });
                }
                crate::core::services::notify("收到来自 iPhone 的文本（已可 ⌘V）", &preview);
                tracing::info!(
                    chars = text.chars().count(),
                    pin,
                    "已接收 iCloud 收件箱文本"
                );
            }
            InboxPayload::Image(img_path) => {
                if handle_inbox_image(state, &img_path) {
                    let _ = fs::remove_file(&img_path);
                }
            }
            InboxPayload::File(file_path) => {
                handle_inbox_file(state, &file_path);
            }
        }
    }
}

fn handle_inbox_image(state: &AppState, src: &Path) -> bool {
    let dest_dir = active_image_storage_dir();
    let _ = fs::create_dir_all(&dest_dir);

    let ext = src
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("png")
        .to_lowercase();

    let (work_path, cleanup_tmp) = if ext == "heic" {
        // 临时转码落本机 tmp，不污染 iCloud 同步目录
        let tmp_dir = crate::storage::data_dir().join("tmp-shortcuts");
        let _ = fs::create_dir_all(&tmp_dir);
        let tmp_png = tmp_dir.join(format!("iphone_tmp_{}.png", uuid::Uuid::new_v4()));
        let status = Command::new("/usr/bin/sips")
            .args(["-s", "format", "png"])
            .arg(src)
            .arg("--out")
            .arg(&tmp_png)
            .status();
        if status.map(|s| s.success()).unwrap_or(false) && tmp_png.is_file() {
            (tmp_png, true)
        } else {
            return false;
        }
    } else {
        (src.to_path_buf(), false)
    };

    let Ok(bytes) = fs::read(&work_path) else {
        if cleanup_tmp {
            let _ = fs::remove_file(&work_path);
        }
        return false;
    };
    let (width, height) = image::image_dimensions(&work_path).unwrap_or((0, 0));

    let mut hasher = Sha256::new();
    hasher.update(&bytes);
    let hex: String = hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let final_ext = if ext == "heic" { "png" } else { ext.as_str() };
    let dest = dest_dir.join(format!("clip_{}.{}", &hex[..32], final_ext));
    if !dest.exists() && fs::write(&dest, &bytes).is_err() {
        if cleanup_tmp {
            let _ = fs::remove_file(&work_path);
        }
        return false;
    }
    if cleanup_tmp {
        let _ = fs::remove_file(&work_path);
    }

    let dest_str = dest.to_string_lossy().into_owned();
    let _ = state.capture_clip_event(ClipEvent {
        content: ClipContent::Image {
            path: dest_str.clone(),
            width,
            height,
        },
        source_app: Some("iPhone".to_string()),
        remote: true,
    });
    let _ = state.paste.copy_image_file(&dest_str, width, height);
    state.sync_recent_media_bridge();
    let label = if width > 0 && height > 0 {
        format!("{width} × {height} · 已入剪贴板与刘海")
    } else {
        "已入剪贴板与刘海「最近剪贴」".to_string()
    };
    crate::core::services::notify("收到来自 iPhone 的图片", &label);
    tracing::info!(width, height, path = %dest_str, "已接收 iCloud 收件箱图片");
    true
}

fn handle_inbox_file(state: &AppState, src: &Path) {
    let fname = src
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("iPhone文件")
        .to_string();

    // 历史记录指向持久目录 `data/files/`，暂存架另拿一份副本（它 24h 后会清理自己的 `_incoming/`）。
    let files_dir = crate::storage::files_dir();
    let _ = fs::create_dir_all(&files_dir);
    let safe_name: String = fname
        .chars()
        .map(|c| if c == '/' || c.is_control() { '_' } else { c })
        .collect();
    let persistent = files_dir.join(format!("inbox_{}_{}", now_ms(), safe_name));
    let moved = fs::rename(src, &persistent).is_ok()
        || (fs::copy(src, &persistent).is_ok() && fs::remove_file(src).is_ok());
    if !moved {
        return;
    }

    let persistent_str = persistent.to_string_lossy().into_owned();
    #[cfg(target_os = "macos")]
    {
        if let Ok(c_path) = std::ffi::CString::new(persistent_str.as_bytes()) {
            unsafe {
                halo_notch_shelf_stage_file(c_path.as_ptr(), false);
            }
        }
    }

    let _ = state.capture_clip_event(ClipEvent {
        content: ClipContent::Files(vec![persistent_str]),
        source_app: Some("iPhone".to_string()),
        remote: true,
    });
    crate::core::services::notify(
        "收到来自 iPhone 的文件",
        &format!("「{fname}」已放入刘海暂存架"),
    );
    tracing::info!(file = %fname, "已接收 iCloud 收件箱文件并转入刘海暂存架");
}

// ── 5. 自动生成 Apple 官方签名 `.shortcut` 快捷指令包 ──────────────────────

fn cloud_docs_halo_folder_xml(param_key: &str) -> String {
    format!(
        "\t\t\t\t<key>{param_key}</key>\n\
\t\t\t\t<dict>\n\
\t\t\t\t\t<key>displayName</key>\n\
\t\t\t\t\t<string>Halo</string>\n\
\t\t\t\t\t<key>fileLocation</key>\n\
\t\t\t\t\t<dict>\n\
\t\t\t\t\t\t<key>WFFileLocationType</key>\n\
\t\t\t\t\t\t<string>iCloud</string>\n\
\t\t\t\t\t\t<key>relativeSubpath</key>\n\
\t\t\t\t\t\t<string>com~apple~CloudDocs/Halo</string>\n\
\t\t\t\t\t</dict>\n\
\t\t\t\t\t<key>filename</key>\n\
\t\t\t\t\t<string>Halo</string>\n\
\t\t\t\t</dict>\n"
    )
}

pub(crate) fn build_shortcut_send_to_mac_xml(use_cloud_docs: bool) -> String {
    let folder_xml = if use_cloud_docs {
        cloud_docs_halo_folder_xml("WFFolder")
    } else {
        String::new()
    };
    let dest_path = if use_cloud_docs {
        "收件箱/"
    } else {
        "Halo/收件箱/"
    };
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>WFWorkflowActions</key>
	<array>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.documentpicker.save</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>UUID</key>
				<string>A1000001-1111-4111-8111-000000000001</string>
				<key>WFAskWhereToSave</key>
				<false/>
				<key>WFFileDestinationPath</key>
				<string>{dest_path}</string>
{folder_xml}				<key>WFInput</key>
				<dict>
					<key>Value</key>
					<dict>
						<key>Type</key>
						<string>ExtensionInput</string>
					</dict>
					<key>WFSerializationType</key>
					<string>WFTextTokenAttachment</string>
				</dict>
				<key>WFSaveFileOverwrite</key>
				<false/>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.notification</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>WFNotificationActionBody</key>
				<string>将自动进入 Mac 剪贴板或刘海暂存架</string>
				<key>WFNotificationActionTitle</key>
				<string>已发送到 Mac (Halo)</string>
			</dict>
		</dict>
	</array>
	<key>WFWorkflowClientVersion</key>
	<string>2612.0.4</string>
	<key>WFWorkflowHasShortcutInputVariables</key>
	<true/>
	<key>WFWorkflowIcon</key>
	<dict>
		<key>WFWorkflowIconGlyphNumber</key>
		<integer>59771</integer>
		<key>WFWorkflowIconStartColor</key>
		<integer>463140863</integer>
	</dict>
	<key>WFWorkflowImportQuestions</key>
	<array/>
	<key>WFWorkflowInputContentItemClasses</key>
	<array>
		<string>WFStringContentItem</string>
		<string>WFURLContentItem</string>
		<string>WFImageContentItem</string>
		<string>WFPDFContentItem</string>
		<string>WFRichTextContentItem</string>
		<string>WFGenericFileContentItem</string>
	</array>
	<key>WFWorkflowMinimumClientVersion</key>
	<integer>900</integer>
	<key>WFWorkflowMinimumClientVersionString</key>
	<string>900</string>
	<key>WFWorkflowNoInputBehavior</key>
	<dict>
		<key>Name</key>
		<string>WFWorkflowNoInputBehaviorGetClipboard</string>
		<key>Parameters</key>
		<dict/>
	</dict>
	<key>WFWorkflowTypes</key>
	<array>
		<string>ActionExtension</string>
		<string>NCWidget</string>
	</array>
</dict>
</plist>
"#
    )
}

pub(crate) fn build_shortcut_get_mac_clipboard_xml(use_cloud_docs: bool) -> String {
    let folder_xml = if use_cloud_docs {
        cloud_docs_halo_folder_xml("WFFile")
    } else {
        String::new()
    };
    let get_path = if use_cloud_docs {
        "最近文本.json"
    } else {
        "Halo/最近文本.json"
    };
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>WFWorkflowActions</key>
	<array>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.documentpicker.open</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>UUID</key>
				<string>B2000001-2222-4222-8222-000000000001</string>
{folder_xml}				<key>WFFileErrorIfNotFound</key>
				<true/>
				<key>WFGetFilePath</key>
				<string>{get_path}</string>
				<key>WFShowFilePicker</key>
				<false/>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.getvalueforkey</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>UUID</key>
				<string>B2000002-2222-4222-8222-000000000002</string>
				<key>WFDictionaryKey</key>
				<string>items</string>
				<key>WFInput</key>
				<dict>
					<key>Value</key>
					<dict>
						<key>OutputName</key>
						<string>文件</string>
						<key>OutputUUID</key>
						<string>B2000001-2222-4222-8222-000000000001</string>
						<key>Type</key>
						<string>ActionOutput</string>
					</dict>
					<key>WFSerializationType</key>
					<string>WFTextTokenAttachment</string>
				</dict>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.choosefromlist</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>UUID</key>
				<string>B2000003-2222-4222-8222-000000000003</string>
				<key>WFChooseFromListActionPrompt</key>
				<string>选择要复制的 Mac 剪贴板</string>
				<key>WFInput</key>
				<dict>
					<key>Value</key>
					<dict>
						<key>OutputName</key>
						<string>词典值</string>
						<key>OutputUUID</key>
						<string>B2000002-2222-4222-8222-000000000002</string>
						<key>Type</key>
						<string>ActionOutput</string>
					</dict>
					<key>WFSerializationType</key>
					<string>WFTextTokenAttachment</string>
				</dict>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.setclipboard</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>WFInput</key>
				<dict>
					<key>Value</key>
					<dict>
						<key>OutputName</key>
						<string>选取的项目</string>
						<key>OutputUUID</key>
						<string>B2000003-2222-4222-8222-000000000003</string>
						<key>Type</key>
						<string>ActionOutput</string>
					</dict>
					<key>WFSerializationType</key>
					<string>WFTextTokenAttachment</string>
				</dict>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.notification</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>WFNotificationActionBody</key>
				<string>已复制到 iPhone 剪贴板</string>
				<key>WFNotificationActionTitle</key>
				<string>Halo</string>
			</dict>
		</dict>
	</array>
	<key>WFWorkflowClientVersion</key>
	<string>2612.0.4</string>
	<key>WFWorkflowIcon</key>
	<dict>
		<key>WFWorkflowIconGlyphNumber</key>
		<integer>59761</integer>
		<key>WFWorkflowIconStartColor</key>
		<integer>4282601983</integer>
	</dict>
	<key>WFWorkflowImportQuestions</key>
	<array/>
	<key>WFWorkflowInputContentItemClasses</key>
	<array>
		<string>WFStringContentItem</string>
	</array>
	<key>WFWorkflowMinimumClientVersion</key>
	<integer>900</integer>
	<key>WFWorkflowMinimumClientVersionString</key>
	<string>900</string>
	<key>WFWorkflowTypes</key>
	<array>
		<string>NCWidget</string>
	</array>
</dict>
</plist>
"#
    )
}

pub(crate) fn build_shortcut_get_mac_screenshot_xml(use_cloud_docs: bool) -> String {
    let folder_xml = if use_cloud_docs {
        cloud_docs_halo_folder_xml("WFFile")
    } else {
        String::new()
    };
    let get_path = if use_cloud_docs {
        "最近图片/最新截图.png"
    } else {
        "Halo/最近图片/最新截图.png"
    };
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>WFWorkflowActions</key>
	<array>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.documentpicker.open</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>UUID</key>
				<string>C3000001-3333-4333-8333-000000000001</string>
{folder_xml}				<key>WFFileErrorIfNotFound</key>
				<true/>
				<key>WFGetFilePath</key>
				<string>{get_path}</string>
				<key>WFShowFilePicker</key>
				<false/>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.setclipboard</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>WFInput</key>
				<dict>
					<key>Value</key>
					<dict>
						<key>OutputName</key>
						<string>文件</string>
						<key>OutputUUID</key>
						<string>C3000001-3333-4333-8333-000000000001</string>
						<key>Type</key>
						<string>ActionOutput</string>
					</dict>
					<key>WFSerializationType</key>
					<string>WFTextTokenAttachment</string>
				</dict>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.previewdocument</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>WFInput</key>
				<dict>
					<key>Value</key>
					<dict>
						<key>OutputName</key>
						<string>文件</string>
						<key>OutputUUID</key>
						<string>C3000001-3333-4333-8333-000000000001</string>
						<key>Type</key>
						<string>ActionOutput</string>
					</dict>
					<key>WFSerializationType</key>
					<string>WFTextTokenAttachment</string>
				</dict>
			</dict>
		</dict>
	</array>
	<key>WFWorkflowClientVersion</key>
	<string>2612.0.4</string>
	<key>WFWorkflowIcon</key>
	<dict>
		<key>WFWorkflowIconGlyphNumber</key>
		<integer>59722</integer>
		<key>WFWorkflowIconStartColor</key>
		<integer>1440408063</integer>
	</dict>
	<key>WFWorkflowImportQuestions</key>
	<array/>
	<key>WFWorkflowInputContentItemClasses</key>
	<array>
		<string>WFImageContentItem</string>
	</array>
	<key>WFWorkflowMinimumClientVersion</key>
	<integer>900</integer>
	<key>WFWorkflowMinimumClientVersionString</key>
	<string>900</string>
	<key>WFWorkflowTypes</key>
	<array>
		<string>NCWidget</string>
	</array>
</dict>
</plist>
"#
    )
}

pub(crate) fn build_shortcut_post_to_shared_album_xml(use_cloud_docs: bool) -> String {
    let folder_xml = if use_cloud_docs {
        cloud_docs_halo_folder_xml("WFFile")
    } else {
        String::new()
    };
    let get_path = if use_cloud_docs {
        "最近图片/最新截图.png"
    } else {
        "Halo/最近图片/最新截图.png"
    };
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>WFWorkflowActions</key>
	<array>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.documentpicker.open</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>UUID</key>
				<string>D4000001-4444-4444-8444-000000000001</string>
{folder_xml}				<key>WFFileErrorIfNotFound</key>
				<true/>
				<key>WFGetFilePath</key>
				<string>{get_path}</string>
				<key>WFShowFilePicker</key>
				<false/>
			</dict>
		</dict>
		<dict>
			<key>WFWorkflowActionIdentifier</key>
			<string>is.workflow.actions.shareextension.com.apple.mobileslideshow.StreamShareService</string>
			<key>WFWorkflowActionParameters</key>
			<dict>
				<key>WFInput</key>
				<dict>
					<key>Value</key>
					<dict>
						<key>OutputName</key>
						<string>文件</string>
						<key>OutputUUID</key>
						<string>D4000001-4444-4444-8444-000000000001</string>
						<key>Type</key>
						<string>ActionOutput</string>
					</dict>
					<key>WFSerializationType</key>
					<string>WFTextTokenAttachment</string>
				</dict>
			</dict>
		</dict>
	</array>
	<key>WFWorkflowClientVersion</key>
	<string>2612.0.4</string>
	<key>WFWorkflowIcon</key>
	<dict>
		<key>WFWorkflowIconGlyphNumber</key>
		<integer>59722</integer>
		<key>WFWorkflowIconStartColor</key>
		<integer>4251333119</integer>
	</dict>
	<key>WFWorkflowImportQuestions</key>
	<array/>
	<key>WFWorkflowInputContentItemClasses</key>
	<array>
		<string>WFImageContentItem</string>
	</array>
	<key>WFWorkflowMinimumClientVersion</key>
	<integer>900</integer>
	<key>WFWorkflowMinimumClientVersionString</key>
	<string>900</string>
	<key>WFWorkflowTypes</key>
	<array>
		<string>NCWidget</string>
	</array>
</dict>
</plist>
"#
    )
}

pub fn ensure_iphone_shortcuts(root: &Path) {
    let dir = root.join(SUBDIR_SHORTCUTS);
    let _ = fs::create_dir_all(&dir);
    let tmp_dir = crate::storage::data_dir().join("tmp-shortcuts");
    let _ = fs::create_dir_all(&tmp_dir);

    let use_cloud_docs = is_cloud_docs_root(root);
    let target_ver = if use_cloud_docs {
        "v3-clouddocs"
    } else {
        "v3-shortcuts"
    };
    let marker_path = dir.join(SHORTCUTS_VERSION_MARKER);
    let current_ver = fs::read_to_string(&marker_path).unwrap_or_default();
    let force_regen = current_ver.trim() != target_ver;

    let specs: [(&str, String); 4] = [
        (
            "发给 Mac (Halo).shortcut",
            build_shortcut_send_to_mac_xml(use_cloud_docs),
        ),
        (
            "取 Mac 剪贴板.shortcut",
            build_shortcut_get_mac_clipboard_xml(use_cloud_docs),
        ),
        (
            "取 Mac 最新截图.shortcut",
            build_shortcut_get_mac_screenshot_xml(use_cloud_docs),
        ),
        (
            "最新截图发共享相簿.shortcut",
            build_shortcut_post_to_shared_album_xml(use_cloud_docs),
        ),
    ];

    let mut all_ok = true;
    for (name, xml) in specs {
        let out = dir.join(name);
        if !force_regen
            && out.is_file()
            && fs::metadata(&out).map(|m| m.len() > 256).unwrap_or(false)
        {
            continue;
        }
        let raw_path = tmp_dir.join(format!("raw_{name}"));
        let signed_tmp = tmp_dir.join(format!("signed_{name}"));
        if fs::write(&raw_path, xml.as_bytes()).is_err() {
            all_ok = false;
            continue;
        }
        let _ = Command::new("/usr/bin/plutil")
            .args(["-convert", "binary1"])
            .arg(&raw_path)
            .status();
        let status = Command::new("/usr/bin/shortcuts")
            .args(["sign", "--mode", "anyone", "--input"])
            .arg(&raw_path)
            .arg("--output")
            .arg(&signed_tmp)
            .status();
        if status.map(|s| s.success()).unwrap_or(false) && signed_tmp.is_file() {
            let _ = fs::copy(&signed_tmp, &out);
        } else {
            all_ok = false;
        }
        let _ = fs::remove_file(&raw_path);
        let _ = fs::remove_file(&signed_tmp);
    }

    if all_ok {
        let _ = fs::write(&marker_path, target_ver);
    }

    let guide = dir.join("使用说明.md");
    if force_regen || !guide.exists() {
        let loc_hint = if use_cloud_docs {
            "「文件」→「iCloud 云盘」→「Halo」→「iPhone快捷指令」"
        } else {
            "「文件」→「iCloud 云盘」→「快捷指令」→「Halo」→「iPhone快捷指令」"
        };
        let text = format!(
            "# Halo iPhone 联动快捷指令\n\n\
在 iPhone 或 Mac 打开 **{loc_hint}**，依次轻点下面 4 个文件并点「添加快捷指令」（如之前已安装旧版，选「替换」即可）：\n\n\
1. **发给 Mac (Halo).shortcut**：自动挂载到 iPhone 共享菜单（也能绑控制中心/操作按钮直接发手机剪贴板）。分享文字/链接直达 Mac 剪贴板（可立刻 ⌘V），图片直达 Mac 剪贴板与刘海，PDF/表格/文件直达 Mac 刘海暂存架。\n\
2. **取 Mac 剪贴板.shortcut**：一键弹出 Mac 最近 40 条剪贴板，点哪条立刻复制到 iPhone。\n\
3. **取 Mac 最新截图.shortcut**：一键取回 Mac 最新截图并复制到 iPhone 剪贴板 + 全屏预览（可顺手存相册或发微信）。\n\
4. **最新截图发共享相簿.shortcut**：无需开 iCloud 照片备份，一键把 Mac 最新截图发布到你的苹果「共享相簿」，所有设备直接可见。\n\n\
本目录的 `vault/` 保存近 30 天全部剪贴板散件及所有收藏/置顶条目（图片原图单份直存云盘，本机不重复占空间），换电脑或重装系统后 Halo 会自动重建本地索引。\n"
        );
        let _ = fs::write(&guide, text);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn month_bucket_formats_valid_yyyy_mm() {
        // 2026-12-27 12:00 UTC -> 2026-12
        let ms: i64 = 1_798_372_800_000;
        assert_eq!(month_bucket_from_ms(ms), "2026-12");
    }

    #[test]
    fn retention_keeps_30d_and_permanent_pinned_or_favorite() {
        let now = 2_000_000_000_000_i64;
        let cutoff = now - VAULT_RETENTION_MS;
        let old = cutoff - 10_000;
        let fresh = cutoff + 10_000;
        assert!(should_keep_in_vault(fresh, false, false, cutoff));
        assert!(!should_keep_in_vault(old, false, false, cutoff));
        assert!(should_keep_in_vault(old, true, false, cutoff));
        assert!(should_keep_in_vault(old, false, true, cutoff));
    }

    #[test]
    fn vault_writes_all_items_including_sensitive_and_prunes_old() {
        let dir = std::env::temp_dir().join(format!("halo_vault_test_{}", uuid::Uuid::new_v4()));
        ensure_layout(&dir).unwrap();

        let now = now_ms();
        let old_ts = now - VAULT_RETENTION_MS - 86_400_000;

        let secret_item = ClipItem {
            id: 1,
            content_type: ContentType::Text,
            content: ClipContent::Text("sk-live-secret-key".into()),
            preview: "sk-live-secret-key".into(),
            source_app: Some("Notes".into()),
            source_app_icon: None,
            tag: None,
            created_at: now,
            last_used_at: now,
            pinned: false,
            favorite: false,
            sensitive: true,
            size_bytes: 18,
            hash: "aaa111".into(),
            sync_state: SyncState::Local,
        };
        assert!(write_piece_to_vault(&dir, &secret_item, None, false).unwrap());
        assert_eq!(list_vault_item_files(&dir).len(), 1);

        // 写一个超 30 天未收藏的旧散件 + 一个超 30 天已收藏的旧散件，检验滚动清理
        let old_plain = VaultPiece {
            version: 1,
            hash: "old_plain".into(),
            payload: VaultPayload::Text {
                value: "expired".into(),
            },
            source_app: None,
            icon_file: None,
            ocr_text: None,
            created_at: old_ts,
            pinned: false,
            favorite: false,
            sensitive: false,
            tag: None,
        };
        let old_fav = VaultPiece {
            version: 1,
            hash: "old_fav".into(),
            payload: VaultPayload::Text {
                value: "keep forever".into(),
            },
            source_app: None,
            icon_file: None,
            ocr_text: None,
            created_at: old_ts,
            pinned: false,
            favorite: true,
            sensitive: false,
            tag: Some("常用".into()),
        };
        let b = month_bucket_from_ms(old_ts);
        atomic_write(
            &dir.join(SUBDIR_VAULT_ITEMS).join(&b).join("old_plain.json"),
            &serde_json::to_vec(&old_plain).unwrap(),
        )
        .unwrap();
        atomic_write(
            &dir.join(SUBDIR_VAULT_ITEMS).join(&b).join("old_fav.json"),
            &serde_json::to_vec(&old_fav).unwrap(),
        )
        .unwrap();
        assert_eq!(list_vault_item_files(&dir).len(), 3);

        prune_expired_vault(None, &dir, true);
        let remaining: Vec<String> = list_vault_item_files(&dir)
            .into_iter()
            .filter_map(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
            .collect();
        assert_eq!(remaining.len(), 2);
        assert!(remaining.contains(&"aaa111.json".to_string()));
        assert!(remaining.contains(&"old_fav.json".to_string()));
        assert!(!remaining.contains(&"old_plain.json".to_string()));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn webloc_and_ini_url_extractors_parse_cleanly() {
        let webloc = r#"<?xml version="1.0"?><plist><dict><key>URL</key><string>https://github.com/Dyt151/halo</string></dict></plist>"#;
        assert_eq!(
            extract_webloc_url(webloc).as_deref(),
            Some("https://github.com/Dyt151/halo")
        );
        let ini = "[InternetShortcut]\nURL=https://example.com/a?x=1\n";
        assert_eq!(
            extract_ini_url(ini).as_deref(),
            Some("https://example.com/a?x=1")
        );
    }

    #[test]
    fn classify_inbox_distinguishes_text_json_images_and_files() {
        let dir = std::env::temp_dir().join(format!("halo_icloud_test_{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();

        let txt = dir.join("note.txt");
        fs::write(&txt, "你好 Mac").unwrap();
        assert!(matches!(
            classify_inbox_file(&txt),
            Some(InboxPayload::Text { ref text, pin: false }) if text == "你好 Mac"
        ));

        let pin_json = dir.join("cmd.json");
        fs::write(&pin_json, r#"{"text":"贴屏文字","pin":true}"#).unwrap();
        assert!(matches!(
            classify_inbox_file(&pin_json),
            Some(InboxPayload::Text { ref text, pin: true }) if text == "贴屏文字"
        ));

        let plain_json = dir.join("package.json");
        fs::write(&plain_json, r#"{"name":"demo"}"#).unwrap();
        assert!(matches!(
            classify_inbox_file(&plain_json),
            Some(InboxPayload::File(_))
        ));

        let img = dir.join("photo.heic");
        fs::write(&img, b"fake").unwrap();
        assert!(matches!(
            classify_inbox_file(&img),
            Some(InboxPayload::Image(_))
        ));

        let pdf = dir.join("report.pdf");
        fs::write(&pdf, b"%PDF-1.4").unwrap();
        assert!(matches!(
            classify_inbox_file(&pdf),
            Some(InboxPayload::File(_))
        ));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn vault_image_already_in_vault_reuses_single_file_and_direct_reads() {
        let dir =
            std::env::temp_dir().join(format!("halo_vault_img_test_{}", uuid::Uuid::new_v4()));
        ensure_layout(&dir).unwrap();

        let direct_img = dir.join(SUBDIR_VAULT_FILES).join("clip_abc123.png");
        fs::write(&direct_img, b"fake-png-bytes").unwrap();

        let now = now_ms();
        let item = ClipItem {
            id: 7,
            content_type: ContentType::Image,
            content: ClipContent::Image {
                path: direct_img.to_string_lossy().into_owned(),
                width: 320,
                height: 240,
            },
            preview: "🖼".into(),
            source_app: Some("ScreenCapture".into()),
            source_app_icon: None,
            tag: None,
            created_at: now,
            last_used_at: now,
            pinned: false,
            favorite: false,
            sensitive: false,
            size_bytes: 14,
            hash: "img_hash_777".into(),
            sync_state: SyncState::Local,
        };

        assert!(write_piece_to_vault(&dir, &item, Some("截图识别文字".into()), false).unwrap());
        // 不得在 vault/files/ 里复制出第二份 `img_hash_777.png`
        let file_names: Vec<String> = fs::read_dir(dir.join(SUBDIR_VAULT_FILES))
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(file_names, vec!["clip_abc123.png".to_string()]);

        // vault_piece_to_clip 必须直接指向 vault/files/clip_abc123.png，不拷贝回本地 files_dir，并保留 OCR 摘要
        let piece_path = list_vault_item_files(&dir).pop().unwrap();
        let piece: VaultPiece = serde_json::from_slice(&fs::read(&piece_path).unwrap()).unwrap();
        let (rebuilt, is_img, ocr_text) = vault_piece_to_clip(&dir, &piece, None).unwrap();
        assert!(is_img);
        assert_eq!(ocr_text.as_deref(), Some("截图识别文字"));
        assert_eq!(rebuilt.preview, "截图识别文字");
        assert_eq!(
            rebuilt.content,
            ClipContent::Image {
                path: direct_img.to_string_lossy().into_owned(),
                width: 320,
                height: 240,
            }
        );

        // 新落盘的孤儿图在 10 分钟保护窗内不被误清；强制清空模式才会立即回收
        let orphan = dir.join(SUBDIR_VAULT_FILES).join("clip_fresh_orphan.png");
        fs::write(&orphan, b"fresh").unwrap();
        assert_eq!(prune_orphan_vault_files(&dir, false), 0);
        assert!(orphan.is_file());
        assert_eq!(prune_orphan_vault_files(&dir, true), 1);
        assert!(!orphan.exists());

        // 模拟跨月重复复制同一张图：应更新 created_at、清掉旧月分桶，并保留既有 OCR 文本
        let mut recopied = item.clone();
        let next_month_ts = now + 35 * 86_400_000;
        recopied.created_at = next_month_ts;
        recopied.preview = "🖼".into();
        assert!(write_piece_to_vault(&dir, &recopied, None, true).unwrap());
        let pieces_after = list_vault_item_files(&dir);
        assert_eq!(
            pieces_after.len(),
            1,
            "跨月重复复制不得在旧月份留下第二份散件"
        );
        let fresh_piece: VaultPiece =
            serde_json::from_slice(&fs::read(&pieces_after[0]).unwrap()).unwrap();
        assert_eq!(fresh_piece.created_at, next_month_ts);
        assert_eq!(fresh_piece.ocr_text.as_deref(), Some("截图识别文字"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn cloud_docs_shortcuts_xml_embeds_icloud_root_location() {
        let send = build_shortcut_send_to_mac_xml(true);
        assert!(send.contains("<key>WFFolder</key>"));
        assert!(send.contains("<string>com~apple~CloudDocs/Halo</string>"));
        assert!(send.contains("<string>收件箱/</string>"));

        let get_clip = build_shortcut_get_mac_clipboard_xml(true);
        assert!(get_clip.contains("<key>WFFile</key>"));
        assert!(get_clip.contains("<string>com~apple~CloudDocs/Halo</string>"));
        assert!(get_clip.contains("<string>最近文本.json</string>"));

        let get_shot = build_shortcut_get_mac_screenshot_xml(true);
        assert!(get_shot.contains("<key>WFFile</key>"));
        assert!(get_shot.contains("<string>最近图片/最新截图.png</string>"));
    }
}
