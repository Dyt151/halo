//! 剪贴板与历史相关命令。

use tauri::{Emitter, State};

use crate::core::clipboard::types::{ClipContent, ClipItem, HistoryQuery};
use crate::core::history::HistoryStats;
use crate::core::paste::PasteOutcome;
use crate::error::{AppError, CommandResult};
use crate::state::AppState;

#[tauri::command]
pub fn list_clips(state: State<'_, AppState>, query: HistoryQuery) -> CommandResult<Vec<ClipItem>> {
    state.history.query(query)
}

#[tauri::command]
pub fn get_clip(state: State<'_, AppState>, id: i64) -> CommandResult<ClipItem> {
    state.history.get(id)
}

/// 面板/托盘请求主窗口落到指定页（None = 仅唤出）。
#[tauri::command]
pub fn open_main_window(app: tauri::AppHandle, page: Option<String>) {
    // 这个值会经事件送回前端做路由：只收短标识符。不是白名单（前端加页时
    // 不必同步改后端），但挡掉控制字符/超长字符串这类明显不合理的负载。
    let page = page.map(|p| p.trim().to_string()).filter(|p| {
        !p.is_empty()
            && p.len() <= 32
            && p.chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
    });
    crate::window::show_main_window_with_page(&app, page);
}

/// 主窗口挂载时取出待跳转页（Rust 侧存储，跨 webview 可信）。
#[tauri::command]
pub fn consume_pending_page() -> Option<String> {
    crate::window::consume_pending_page()
}

#[tauri::command]
pub fn paste_clip(state: State<'_, AppState>, id: i64) -> CommandResult<PasteOutcome> {
    state.paste_and_finish(id)
}

#[tauri::command]
pub fn paste_clip_plain(state: State<'_, AppState>, id: i64) -> CommandResult<PasteOutcome> {
    state.paste_plain_and_finish(id)
}

#[tauri::command]
pub fn copy_clip(state: State<'_, AppState>, id: i64) -> CommandResult<ClipContent> {
    state.paste.copy_to_clipboard(id)
}

/// 识别图片条目中的文字并复制到剪贴板（命中已缓存 OCR 时直接复用，否则现跑 Vision）。
#[tauri::command]
pub async fn copy_clip_ocr(state: State<'_, AppState>, id: i64) -> CommandResult<String> {
    let item = state.history.get(id)?;
    let path = match item.content {
        ClipContent::Image { path, .. } => path,
        _ => {
            return Err(AppError::new(1004, "仅图片条目支持提取图中文字"));
        }
    };

    let cached = state.history.get_search_text(id)?;
    let text = if let Some(existing) = cached {
        existing
    } else {
        let recognized =
            tauri::async_runtime::spawn_blocking(move || crate::core::ocr::recognize_file(&path))
                .await
                .map_err(AppError::internal)?;
        let Some(text) = recognized else {
            return Ok(String::new());
        };
        let _ = state.history.update_image_ocr_text(id, &text);
        crate::core::icloud::sync_clip_ocr(&state, id, text.clone());
        text
    };

    state.paste.copy_plain_text(&text)?;
    Ok(text)
}

/// 把剪贴板图片或文字条目贴到屏幕上（独立无边框置顶浮窗）。
#[tauri::command]
pub fn pin_image_to_screen(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    id: i64,
) -> CommandResult<String> {
    let item = state.history.get(id)?;
    let decrypted = crate::core::sensitivity::decrypt_content(&item.content)
        .map_err(|msg| AppError::new(1005, msg))?;
    match decrypted {
        ClipContent::Image {
            path,
            width,
            height,
        } => {
            if !std::path::Path::new(&path).exists() {
                return Err(AppError::new(1005, "图片原文件不存在，可能已被清理"));
            }
            crate::window::open_pin_image_window(&app, id, path, width, height, item.source_app)
                .map_err(|msg| AppError::new(1006, msg))
        }
        ClipContent::Text(text) => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                return Err(AppError::new(1004, "空白文本无需贴到屏幕"));
            }
            crate::window::open_pin_text_window(&app, id, text, item.source_app)
                .map_err(|msg| AppError::new(1006, msg))
        }
        ClipContent::Html(html) => {
            let text = ClipContent::Html(html).search_text();
            if text.trim().is_empty() {
                return Err(AppError::new(1004, "空白内容无需贴到屏幕"));
            }
            crate::window::open_pin_text_window(&app, id, text, item.source_app)
                .map_err(|msg| AppError::new(1006, msg))
        }
        _ => Err(AppError::new(1004, "仅图片与文本条目支持贴到屏幕")),
    }
}

/// 贴图窗口挂载时读取自己对应的图片/文字元数据。
#[tauri::command]
pub fn get_pin_image(
    window: tauri::WebviewWindow,
) -> CommandResult<crate::window::PinImagePayload> {
    crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))
}

/// 贴图窗口缩放（围绕窗口中心等比调整尺寸）。
#[tauri::command]
pub fn resize_pin_window(
    window: tauri::WebviewWindow,
    width: f64,
    height: f64,
) -> CommandResult<()> {
    crate::window::resize_pin_window(&window, width, height).map_err(|msg| AppError::new(1006, msg))
}

/// 关闭当前贴图窗口并释放元数据。
#[tauri::command]
pub fn close_pin_window(window: tauri::WebviewWindow) -> CommandResult<()> {
    let label = window.label().to_string();
    crate::window::remove_pin_payload(&label);
    window.close().map_err(AppError::internal)
}

/// 一键关闭全部贴图窗口。
#[tauri::command]
pub fn close_all_pins(app: tauri::AppHandle) -> usize {
    crate::window::close_all_pin_windows(&app)
}

/// 把当前贴图/文字便签内容复制到剪贴板（同时兼容历史条目 `clip_id > 0` 与原生截图/划词贴屏 `clip_id == 0`）。
#[tauri::command]
pub fn copy_pin_content(
    window: tauri::WebviewWindow,
    state: State<'_, AppState>,
) -> CommandResult<()> {
    let payload = crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))?;
    if payload.clip_id > 0 {
        state.paste.copy_to_clipboard(payload.clip_id)?;
        return Ok(());
    }
    if payload.kind == "text" {
        let text = payload.text.unwrap_or_default();
        if text.is_empty() {
            return Err(AppError::new(1004, "便签内容为空"));
        }
        return state.paste.copy_plain_text(&text);
    }
    if payload.path.is_empty() || !std::path::Path::new(&payload.path).exists() {
        return Err(AppError::new(1005, "图片原文件不存在"));
    }
    state
        .paste
        .copy_image_file(&payload.path, payload.width, payload.height)
}

/// 识别当前图片贴图里的文字并复制到剪贴板（同时兼容历史条目与原生截图贴屏）。
#[tauri::command]
pub async fn copy_pin_ocr(
    window: tauri::WebviewWindow,
    state: State<'_, AppState>,
) -> CommandResult<String> {
    let payload = crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))?;
    if payload.clip_id > 0 {
        return copy_clip_ocr(state, payload.clip_id).await;
    }
    if payload.kind != "image" || payload.path.is_empty() {
        return Err(AppError::new(1004, "仅图片贴图支持提取图中文字"));
    }
    let path = payload.path.clone();
    let recognized =
        tauri::async_runtime::spawn_blocking(move || crate::core::ocr::recognize_file(&path))
            .await
            .map_err(|e| AppError::internal(e))?;
    let Some(text) = recognized else {
        return Ok(String::new());
    };
    state.paste.copy_plain_text(&text)?;
    Ok(text)
}

/// 调用 macOS 原生苹果翻译气泡翻译当前贴图文字（图片贴图先走本地 Vision OCR 提字）。
#[tauri::command]
pub async fn pin_translate(window: tauri::WebviewWindow) -> CommandResult<bool> {
    let payload = crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))?;
    let text = if payload.kind == "text" {
        payload.text.unwrap_or_default().trim().to_string()
    } else if !payload.path.is_empty() {
        let path = payload.path.clone();
        tauri::async_runtime::spawn_blocking(move || crate::core::ocr::recognize_file(&path))
            .await
            .map_err(|e| AppError::internal(e))?
            .unwrap_or_default()
            .trim()
            .to_string()
    } else {
        String::new()
    };
    if text.is_empty() {
        return Ok(false);
    }
    crate::core::snap::translate_at_cursor(&text);
    Ok(true)
}

/// 把当前贴图原图或文字便签一键发给 Gemini 原生迷你对话小窗解读。
#[tauri::command]
pub fn pin_ask_ai(window: tauri::WebviewWindow) -> CommandResult<()> {
    let payload = crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))?;
    if payload.kind == "text" {
        let text = payload.text.unwrap_or_default();
        if text.trim().is_empty() {
            return Err(AppError::new(1004, "便签内容为空"));
        }
        let prompt =
            format!("请用简洁清晰的中文解读下面这段内容（直接给结论，不要客套）：\n\n{text}");
        crate::core::snap::ask_ai_popup("Gemini · 贴图", &prompt, 0.0, 0.0);
        return Ok(());
    }
    if payload.path.is_empty() || !std::path::Path::new(&payload.path).exists() {
        return Err(AppError::new(1005, "图片原文件不存在"));
    }
    crate::core::snap::ask_ai_image(&payload.path, "请帮我解读这张贴图里的内容：");
    Ok(())
}

/// 用 macOS 原生苹果翻译气泡翻译历史条目（文本直接译；图片先复用已缓存 OCR 或现场识别）。
#[tauri::command]
pub async fn translate_clip(state: State<'_, AppState>, id: i64) -> CommandResult<bool> {
    let item = state.history.get(id)?;
    let content = crate::core::sensitivity::decrypt_content(&item.content)
        .map_err(|msg| AppError::new(1005, msg))?;
    let text = match content {
        ClipContent::Text(s) => s.trim().to_string(),
        ClipContent::Html(h) => ClipContent::Html(h).search_text().trim().to_string(),
        ClipContent::Image { path, .. } => {
            if let Ok(Some(cached)) = state.history.get_search_text(id) {
                cached.trim().to_string()
            } else {
                let p = path.clone();
                let recognized = tauri::async_runtime::spawn_blocking(move || {
                    crate::core::ocr::recognize_file(&p)
                })
                .await
                .map_err(|e| AppError::internal(e))?;
                if let Some(ref t) = recognized {
                    let _ = state.history.update_image_ocr_text(id, t);
                    crate::core::icloud::sync_clip_ocr(&state, id, t.clone());
                }
                recognized.unwrap_or_default().trim().to_string()
            }
        }
        ClipContent::Files(_) => String::new(),
    };
    if text.is_empty() {
        return Ok(false);
    }
    crate::core::snap::translate_at_cursor(&text);
    Ok(true)
}

/// 把历史条目一键送进 Gemini 迷你对话小窗（图片发原图看图解读，文本发摘要解读）。
#[tauri::command]
pub fn ask_ai_clip(state: State<'_, AppState>, id: i64) -> CommandResult<()> {
    let item = state.history.get(id)?;
    let content = crate::core::sensitivity::decrypt_content(&item.content)
        .map_err(|msg| AppError::new(1005, msg))?;
    match content {
        ClipContent::Image { path, .. } => {
            if path.is_empty() || !std::path::Path::new(&path).exists() {
                return Err(AppError::new(1005, "图片原文件不存在"));
            }
            crate::core::snap::ask_ai_image(&path, "请帮我解读这张图片里的内容：");
            Ok(())
        }
        ClipContent::Text(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                return Err(AppError::new(1004, "文本内容为空"));
            }
            let prompt = format!(
                "请用简洁清晰的中文解读下面这段内容（直接给结论，不要客套）：\n\n{trimmed}"
            );
            crate::core::snap::ask_ai_popup("Gemini · 剪贴板", &prompt, 0.0, 0.0);
            Ok(())
        }
        ClipContent::Html(h) => {
            let plain = ClipContent::Html(h).search_text();
            let trimmed = plain.trim();
            if trimmed.is_empty() {
                return Err(AppError::new(1004, "内容为空"));
            }
            let prompt = format!(
                "请用简洁清晰的中文解读下面这段内容（直接给结论，不要客套）：\n\n{trimmed}"
            );
            crate::core::snap::ask_ai_popup("Gemini · 剪贴板", &prompt, 0.0, 0.0);
            Ok(())
        }
        ClipContent::Files(_) => Err(AppError::new(1004, "暂不支持直接问 AI 文件路径")),
    }
}

/// 通过 macOS 原生隔空投送发送剪贴板里的图片或文件条目。
#[tauri::command]
pub fn airdrop_clip(state: State<'_, AppState>, id: i64) -> CommandResult<()> {
    let item = state.history.get(id)?;
    let path = match item.content {
        ClipContent::Image { path, .. } => path,
        ClipContent::Files(paths) => paths.into_iter().next().unwrap_or_default(),
        _ => return Err(AppError::new(1004, "仅图片或文件支持隔空投送")),
    };
    if path.is_empty() || !std::path::Path::new(&path).exists() {
        return Err(AppError::new(1005, "原文件不存在"));
    }
    crate::core::snap::airdrop_file(&path);
    Ok(())
}

/// 把剪贴板图片发送到「共享相簿 / 照片」（无需开启 iCloud 照片备份）。
#[tauri::command]
pub fn share_clip_to_album(state: State<'_, AppState>, id: i64) -> CommandResult<()> {
    let item = state.history.get(id)?;
    let path = match item.content {
        ClipContent::Image { path, .. } => path,
        _ => return Err(AppError::new(1004, "仅图片条目支持发送到共享相簿")),
    };
    if path.is_empty() || !std::path::Path::new(&path).exists() {
        return Err(AppError::new(1005, "图片原文件不存在"));
    }
    crate::core::snap::share_to_album(&path);
    Ok(())
}

/// 把当前图片贴图发送到「共享相簿 / 照片」。
#[tauri::command]
pub fn pin_share_to_album(window: tauri::WebviewWindow) -> CommandResult<()> {
    let payload = crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))?;
    if payload.kind != "image" || payload.path.is_empty() {
        return Err(AppError::new(1004, "仅图片贴图支持发送到共享相簿"));
    }
    if !std::path::Path::new(&payload.path).exists() {
        return Err(AppError::new(1005, "图片原文件不存在"));
    }
    crate::core::snap::share_to_album(&payload.path);
    Ok(())
}

/// 通过 macOS 原生隔空投送发送当前图片贴图。
#[tauri::command]
pub fn pin_airdrop(window: tauri::WebviewWindow) -> CommandResult<()> {
    let payload = crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))?;
    if payload.kind != "image" || payload.path.is_empty() {
        return Err(AppError::new(1004, "仅图片贴图支持隔空投送"));
    }
    if !std::path::Path::new(&payload.path).exists() {
        return Err(AppError::new(1005, "图片原文件不存在"));
    }
    crate::core::snap::airdrop_file(&payload.path);
    Ok(())
}

/// 把当前贴图图片另存到桌面，返回保存后的文件名。
#[tauri::command]
pub fn save_pin_image(window: tauri::WebviewWindow) -> CommandResult<String> {
    let payload = crate::window::get_pin_payload(window.label())
        .ok_or_else(|| AppError::new(1005, "找不到贴图数据"))?;
    if payload.kind != "image" || payload.path.is_empty() {
        return Err(AppError::new(1004, "仅图片贴图支持另存为图片"));
    }
    let src = std::path::Path::new(&payload.path);
    if !src.exists() {
        return Err(AppError::new(1005, "图片原文件不存在"));
    }
    let desktop = dirs::desktop_dir()
        .or_else(dirs::home_dir)
        .ok_or_else(|| AppError::new(1006, "找不到桌面目录"))?;
    let ext = src.extension().and_then(|e| e.to_str()).unwrap_or("png");
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let filename = format!("Halo贴图-{ts}.{ext}");
    let dest = desktop.join(&filename);
    std::fs::copy(src, &dest)
        .map_err(|e| AppError::with_details(1006, "保存图片失败", e.to_string()))?;
    Ok(filename)
}

#[tauri::command]
pub fn delete_clip(state: State<'_, AppState>, id: i64) -> CommandResult<()> {
    let hash = state.history.get(id).ok().map(|i| i.hash);
    state.history.delete(id)?;
    let _ = state.app.emit(crate::events::HISTORY_DELETED, id);
    state.sync_recent_media_bridge();
    if let Some(h) = hash {
        crate::core::icloud::delete_clip_piece(h);
    } else {
        crate::core::icloud::schedule_export();
    }
    Ok(())
}

#[tauri::command]
pub fn clear_clips(state: State<'_, AppState>) -> CommandResult<()> {
    let hashes: Vec<String> = state
        .history
        .all()
        .unwrap_or_default()
        .into_iter()
        .map(|i| i.hash)
        .collect();
    state.history.clear()?;
    let _ = state.app.emit(crate::events::HISTORY_DELETED, ());
    state.sync_recent_media_bridge();
    crate::core::icloud::clear_vault_with_hashes(hashes);
    Ok(())
}

#[tauri::command]
pub fn pin_clip(state: State<'_, AppState>, id: i64, pinned: bool) -> CommandResult<()> {
    state.history.pin(id, pinned)?;
    crate::core::icloud::sync_clip_meta(&state, id);
    Ok(())
}

#[tauri::command]
pub fn favorite_clip(state: State<'_, AppState>, id: i64, favorite: bool) -> CommandResult<()> {
    state.history.favorite(id, favorite)?;
    crate::core::icloud::sync_clip_meta(&state, id);
    Ok(())
}

#[tauri::command]
pub fn set_clip_tag(state: State<'_, AppState>, id: i64, tag: Option<String>) -> CommandResult<()> {
    state.history.set_tag(id, tag)?;
    crate::core::icloud::sync_clip_meta(&state, id);
    Ok(())
}

#[tauri::command]
pub fn history_stats(state: State<'_, AppState>) -> CommandResult<HistoryStats> {
    state.history.stats()
}

/// 手动触发一次剪贴板捕获（调试/「立即捕获」用）。
#[tauri::command]
pub fn capture_now(state: State<'_, AppState>) -> CommandResult<Option<ClipItem>> {
    let event = state
        .monitor
        .poll_once()
        .map_err(|e| AppError::new(e.code, e.message))?;
    Ok(event.and_then(|e| state.capture_clip_event(e)))
}
