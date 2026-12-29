//! 应用全局状态：聚合各服务实例，作为 Tauri State 注入。

use std::sync::Arc;

use serde_json::Value;
use tauri::{AppHandle, Emitter};

use crate::config::ConfigService;
use crate::core::clipboard::types::{
    hash_content, ClipContent, ClipEvent, ClipItem, ContentType, SyncState,
};
use crate::core::history::HistoryService;
use crate::core::hotkey::HotkeyManager;
use crate::core::paste::{PasteOutcome, PasteService};
use crate::core::sensitivity::SensitivityDetector;
use crate::core::stack::{StackPasteAllResult, StackPasteEntry};
use crate::core::ClipboardMonitor;
use crate::core::ClipboardStack;
use crate::error::CommandResult;
use crate::modules::{CapabilityGate, MessageBus, ModuleHost};
use crate::sync::SyncManager;

/// 应用全局状态。
#[derive(Clone)]
pub struct AppState {
    pub app: AppHandle,
    pub config: ConfigService,
    pub history: HistoryService,
    pub monitor: ClipboardMonitor,
    pub paste: PasteService,
    pub hotkey: HotkeyManager,
    pub stack: ClipboardStack,
    pub modules: ModuleHost,
    pub sync: SyncManager,
    pub sensitivity: SensitivityDetector,
    pub gate: Arc<CapabilityGate>,
    pub bus: Arc<MessageBus>,
    /// 监控事件通道的发送端：配置变更后重启监控需要重新交给轮询任务。
    pub monitor_tx: tokio::sync::mpsc::UnboundedSender<ClipEvent>,
}

impl AppState {
    /// 处理一条剪贴板事件：敏感识别 → 入库 → 发布事件 → 广播给模块。
    /// 返回入库后的条目（被忽略时返回 None）。
    pub fn process_clip_event(&self, event: ClipEvent) -> Option<ClipItem> {
        self.ingest_clip_event(event, false)
    }

    /// 用户主动触发的「捕获当前剪贴板」。
    ///
    /// 绕过 `monitor_enabled`：关掉监控只是不要后台自动记录，不等于用户不想
    /// 手动抓这一次。不绕的话，监控关着时点那个按钮会毫无反应。
    pub fn capture_clip_event(&self, event: ClipEvent) -> Option<ClipItem> {
        self.ingest_clip_event(event, true)
    }

    fn ingest_clip_event(&self, event: ClipEvent, force: bool) -> Option<ClipItem> {
        let cfg = self.config.get();
        if !force && !cfg.monitor_enabled {
            return None;
        }

        // 按 App 黑名单过滤：来源 App 命中则跳过入库。
        if let Some(source_app) = &event.source_app {
            if is_blacklisted(source_app, &cfg.app_blacklist) {
                tracing::debug!("clipboard from `{source_app}` is blacklisted, skipping");
                return None;
            }
        }

        let remote = event.remote;
        // 先基于原始内容计算去重哈希：Encrypt 策略每次生成随机 nonce，
        // 若对密文算哈希会破坏重复复制去重；Mask 策略已在脱敏串内含原哈希短前缀，同样保持稳定。
        let plaintext_hash = hash_content(&event.content);
        // 敏感内容统一走 `sensitivity::apply`：捕获、导入等所有入库路径共用
        // 同一套策略，避免某条旁路把密码按明文存下来。
        let (sensitive, content) =
            crate::core::sensitivity::apply(&self.sensitivity, cfg.sensitivity, event.content)?;

        let hash = if crate::core::sensitivity::is_encrypted(&content) {
            plaintext_hash
        } else {
            hash_content(&content)
        };
        // 来源 App 图标导出（尽力而为，失败静默降级为 None）。
        // 通用剪贴板来自另一台设备，前台 App 的图标不是真实来源，直接留空。
        let source_app_icon = if remote {
            None
        } else {
            crate::core::appicon::export_frontmost_app_icon()
                .map(|p| p.to_string_lossy().into_owned())
        };
        let item = ClipItem {
            id: 0,
            content_type: content_type_of(&content),
            content: content.clone(),
            preview: content.preview(200),
            source_app: event.source_app,
            source_app_icon,
            tag: None,
            created_at: 0,
            last_used_at: 0,
            pinned: false,
            favorite: false,
            sensitive,
            size_bytes: content.size_bytes(),
            hash,
            sync_state: SyncState::Local,
        };

        match self.history.insert(item.clone()) {
            Ok(id) => {
                // 从库里回读真实记录：带上真实 `created_at` / `last_used_at` 以及重复复制保留下来的 `pinned` / `favorite` / `tag`，
                // 避免前端收到 `created_at = 0`（导致时间显示异常与 `mergeLateArrivals` 失效）或收藏/标签瞬时消失。
                let saved = self.history.get(id).unwrap_or_else(|_| {
                    let mut fallback = item;
                    fallback.id = id;
                    fallback.preview = fallback.content.preview(200);
                    fallback
                });
                let payload = serde_json::to_value(&saved).unwrap_or(Value::Null);

                // 复制入库成功时按配置播放提示音。
                if cfg.sound_enabled {
                    crate::core::sound::play_system_sound();
                }

                // 图片 Vision OCR 改为按需触发（点「提字 / 翻译 / 识别文字」时现跑并回写缓存），
                // 避免每截/复制一张图就常驻 ~120MB 苹果神经网络模型权重，全天保持超低内存。

                // 通知前端（clipboard://changed）与进程内总线（history://created）。
                let _ = self.app.emit(crate::events::CLIPBOARD_CHANGED, &saved);
                self.bus
                    .publish(crate::events::HISTORY_CREATED, payload.clone());
                // 广播给运行中的模块。
                self.modules
                    .broadcast(crate::events::CLIPBOARD_CHANGED, payload);

                // 图片/文件入库后同步更新 `~/.halo/recent-media.json`，
                // 让刘海「最近剪贴」直接引用原文件（零重复落盘、零双倍存储）。
                if matches!(saved.content_type, ContentType::Image | ContentType::Files) {
                    self.sync_recent_media_bridge();
                }

                // 立即异步写为不可变 iCloud 散件（含密码/密钥，按 30 天滚动 + 收藏永久保留）并防抖刷新 iPhone 视图。
                crate::core::icloud::write_clip_piece(saved.clone());

                Some(saved)
            }
            Err(e) => {
                tracing::warn!("history insert failed: {e}");
                None
            }
        }
    }

    /// 同步最近 10 条剪贴板图片/文件索引到 `~/.halo/recent-media.json`，
    /// 供刘海「最近剪贴」直接拖出/贴屏/提字/投送，零拷贝、不占额外磁盘空间。
    pub fn sync_recent_media_bridge(&self) {
        let history = self.history.clone();
        std::thread::spawn(move || {
            let mut items = history
                .query(crate::core::clipboard::types::HistoryQuery {
                    content_type: Some(ContentType::Image),
                    limit: 12,
                    ..Default::default()
                })
                .unwrap_or_default();
            if let Ok(files) = history.query(crate::core::clipboard::types::HistoryQuery {
                content_type: Some(ContentType::Files),
                limit: 12,
                ..Default::default()
            }) {
                items.extend(files);
            }
            items.sort_by(|a, b| b.created_at.cmp(&a.created_at));

            let mut entries: Vec<serde_json::Value> = Vec::with_capacity(10);
            let mut seen = std::collections::HashSet::<String>::new();

            for item in items {
                if entries.len() >= 10 {
                    break;
                }
                match item.content {
                    ClipContent::Image {
                        path,
                        width,
                        height,
                    } => {
                        if path.is_empty() || !seen.insert(path.clone()) {
                            continue;
                        }
                        if !std::path::Path::new(&path).exists() {
                            continue;
                        }
                        let src = item
                            .source_app
                            .as_deref()
                            .filter(|s| !s.is_empty())
                            .unwrap_or("截图");
                        let name = if width > 0 && height > 0 {
                            format!("{src} {width}×{height}")
                        } else {
                            src.to_string()
                        };
                        entries.push(serde_json::json!({
                            "id": format!("clip-{}", item.id),
                            "clip_id": item.id,
                            "kind": "image",
                            "name": name,
                            "path": path,
                            "width": width,
                            "height": height,
                            "added_at": item.created_at,
                        }));
                    }
                    ClipContent::Files(paths) => {
                        for p in paths {
                            if entries.len() >= 10 {
                                break;
                            }
                            if p.is_empty() || !seen.insert(p.clone()) {
                                continue;
                            }
                            let path_ref = std::path::Path::new(&p);
                            if !path_ref.exists() {
                                continue;
                            }
                            let name = path_ref
                                .file_name()
                                .and_then(|n| n.to_str())
                                .unwrap_or("文件")
                                .to_string();
                            entries.push(serde_json::json!({
                                "id": format!("clip-{}-{}", item.id, entries.len()),
                                "clip_id": item.id,
                                "kind": "file",
                                "name": name,
                                "path": p,
                                "width": 0,
                                "height": 0,
                                "added_at": item.created_at,
                            }));
                        }
                    }
                    _ => {}
                }
            }

            let Some(home) = dirs::home_dir() else {
                return;
            };
            use std::sync::atomic::{AtomicU64, Ordering};
            use std::sync::{Mutex, OnceLock};
            static RECENT_MEDIA_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
            static SEQ: AtomicU64 = AtomicU64::new(0);
            let _guard = RECENT_MEDIA_LOCK
                .get_or_init(|| Mutex::new(()))
                .lock()
                .unwrap_or_else(|e| e.into_inner());

            let dir = home.join(".halo");
            let _ = std::fs::create_dir_all(&dir);
            let seq = SEQ.fetch_add(1, Ordering::Relaxed);
            let tmp = dir.join(format!("recent-media.{}.{}.tmp", std::process::id(), seq));
            let dst = dir.join("recent-media.json");
            if let Ok(bytes) = serde_json::to_vec(&entries) {
                if std::fs::write(&tmp, bytes).is_ok() {
                    let _ = std::fs::rename(&tmp, &dst);
                } else {
                    let _ = std::fs::remove_file(&tmp);
                }
            }
        });
    }

    /// 回贴并执行「粘贴后动作」：成功时按配置播放提示音、自动隐藏主窗口。
    pub fn paste_and_finish(&self, id: i64) -> CommandResult<PasteOutcome> {
        let outcome = self.paste.paste(id)?;
        self.after_paste(&outcome);
        Ok(outcome)
    }

    /// 强制以纯文本回贴并执行「粘贴后动作」。
    pub fn paste_plain_and_finish(&self, id: i64) -> CommandResult<PasteOutcome> {
        let outcome = self.paste.paste_plain(id)?;
        self.after_paste(&outcome);
        Ok(outcome)
    }

    /// 粘贴堆栈顶并执行「粘贴后动作」；空栈返回 `None`。
    pub fn paste_stack_top(&self) -> CommandResult<Option<PasteOutcome>> {
        let outcome = self.stack.paste_top(&self.paste)?;
        if let Some(o) = &outcome {
            self.after_paste(o);
        }
        Ok(outcome)
    }

    /// 粘贴栈底（最先入栈）条目并执行「粘贴后动作」；空栈返回 `None`。
    pub fn paste_stack_first(&self) -> CommandResult<Option<StackPasteEntry>> {
        let entry = self.stack.paste_first(&self.paste)?;
        if let Some(e) = &entry {
            self.after_paste(&e.outcome);
        }
        Ok(entry)
    }

    /// 从栈顶到栈底依次粘贴全部条目；全部结束后统一执行一次「粘贴后动作」，
    /// 避免每条粘贴后都隐藏窗口导致后续条目无法送达前台 App。
    pub fn paste_stack_all(&self) -> CommandResult<StackPasteAllResult> {
        let result = self.stack.paste_all(&self.paste)?;
        if result.pasted > 0 {
            self.after_paste_ok();
        }
        Ok(result)
    }

    /// 粘贴成功后的统一收尾：`sound_enabled` 播放提示音；面板是否收起由前端
    /// 播完 140ms 收起动画后自行隐藏（这里只广播 `PASTE_FINISHED`，后端直接
    /// hide 会打断动画与成功提示）。
    fn after_paste(&self, outcome: &PasteOutcome) {
        if !matches!(outcome, PasteOutcome::Pasted) {
            return;
        }
        self.after_paste_ok();
    }

    /// 已知至少一条粘贴成功时的收尾（发送全部等批量场景复用）。
    fn after_paste_ok(&self) {
        let cfg = self.config.get();
        if cfg.sound_enabled {
            crate::core::sound::play_system_sound();
        }
        // 只通知前端：面板窗口在粘贴成功时由前端播完 140ms 收起动画再 hide
        // （后端立即 hide 会把动画与 Toast 一起掐掉）。主窗口不受影响。
        let _ = self.app.emit(crate::events::PASTE_FINISHED, ());
    }
}

/// 判断来源 App 是否命中黑名单（大小写不敏感、子串匹配）。
pub(crate) fn is_blacklisted(source_app: &str, blacklist: &[String]) -> bool {
    let lower = source_app.to_lowercase();
    blacklist
        .iter()
        .any(|b| !b.is_empty() && lower.contains(&b.to_lowercase()))
}

fn content_type_of(content: &ClipContent) -> ContentType {
    match content {
        ClipContent::Text(_) => ContentType::Text,
        ClipContent::Html(_) => ContentType::Html,
        ClipContent::Image { .. } => ContentType::Image,
        ClipContent::Files(_) => ContentType::Files,
    }
}
