//! 悬浮贴图与文字便签窗口（`pin-*`）：把剪贴板图片或文字片段钉在屏幕上置顶对照。
//!
//! 每个贴图都是独立无边框透明窗口，支持多张并存、拖拽移动、平滑阻尼缩放、
//! 透明度切换、OCR 提字、一键存桌面、双击/Esc 关闭以及一键关闭全部贴图。

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use serde::Serialize;
use tauri::{
    AppHandle, LogicalPosition, LogicalSize, Manager, Position, Size, WebviewUrl, WebviewWindow,
    WebviewWindowBuilder,
};

use super::*;

/// 贴图窗口前缀；前端 `isPinWindow()` 与 `capabilities/default.json` 共用此约定。
pub const PIN_WINDOW_PREFIX: &str = "pin-";

static PIN_SEQ: AtomicU64 = AtomicU64::new(1);
static PIN_PAYLOADS: OnceLock<Mutex<HashMap<String, PinImagePayload>>> = OnceLock::new();

fn pin_payloads() -> &'static Mutex<HashMap<String, PinImagePayload>> {
    PIN_PAYLOADS.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Debug, Clone, Serialize)]
pub struct PinImagePayload {
    pub clip_id: i64,
    /// `"image"` 或 `"text"`。
    pub kind: String,
    pub path: String,
    pub text: Option<String>,
    pub source_app: Option<String>,
    pub width: u32,
    pub height: u32,
    pub initial_width: f64,
    pub initial_height: f64,
}

/// 计算贴图窗口的初始逻辑尺寸（point）。
pub(crate) fn compute_pin_size(
    img_w: u32,
    img_h: u32,
    scale: f64,
    work_w: f64,
    work_h: f64,
) -> (f64, f64) {
    let scale = scale.max(1.0);
    let mut w = if img_w > 0 {
        img_w as f64 / scale
    } else {
        420.0
    };
    let mut h = if img_h > 0 {
        img_h as f64 / scale
    } else {
        300.0
    };

    let max_side = w.max(h);
    if max_side < 180.0 && max_side > 0.0 {
        let up = (180.0 / max_side).min(3.0);
        w *= up;
        h *= up;
    }

    let max_w = (work_w * 0.72).max(240.0);
    let max_h = (work_h * 0.72).max(180.0);
    let down = (max_w / w).min(max_h / h).min(1.0);
    w *= down;
    h *= down;

    (w.round().max(120.0), h.round().max(80.0))
}

/// 计算文字便签浮窗的初始逻辑尺寸。
pub(crate) fn compute_text_pin_size(text: &str) -> (f64, f64) {
    let lines: Vec<&str> = text.lines().collect();
    let max_chars = lines.iter().map(|l| l.chars().count()).max().unwrap_or(20);
    let w = (max_chars as f64 * 9.5 + 48.0).clamp(280.0, 520.0);
    let est_lines = lines
        .iter()
        .map(|l| ((l.chars().count() as f64 / ((w - 40.0) / 9.0)).ceil() as usize).max(1))
        .sum::<usize>()
        .max(2);
    let h = (est_lines as f64 * 22.0 + 54.0).clamp(130.0, 420.0);
    (w.round(), h.round())
}

fn pick_monitor_area(app: &AppHandle) -> (f64, f64, f64, f64, f64) {
    let monitor = monitor_at_cursor_app(app);

    if let Some(m) = monitor {
        let s = m.scale_factor().max(1.0);
        let work = m.work_area();
        (
            work.position.x as f64 / s,
            work.position.y as f64 / s,
            work.size.width as f64 / s,
            work.size.height as f64 / s,
            s,
        )
    } else {
        (0.0, 28.0, 1440.0, 860.0, 2.0)
    }
}

fn spawn_pin_window(app: &AppHandle, payload: PinImagePayload) -> Result<String, String> {
    let seq = PIN_SEQ.fetch_add(1, Ordering::Relaxed);
    let label = format!("{PIN_WINDOW_PREFIX}{seq}");

    let (origin_x, origin_y, work_w, work_h, _scale) = pick_monitor_area(app);
    let win_w = if payload.initial_width.is_finite() {
        payload.initial_width.clamp(100.0, work_w.max(100.0))
    } else {
        480.0
    };
    let win_h = if payload.initial_height.is_finite() {
        payload.initial_height.clamp(70.0, work_h.max(70.0))
    } else {
        320.0
    };

    let open_count = pin_payloads().lock_ok().len() as f64;
    let offset = (open_count % 6.0) * 24.0;
    // clamp 要求 min <= max：窗口比工作区大时 max 退化为 min，贴左上角而不是 panic。
    let min_x = origin_x + FLOAT_MARGIN;
    let min_y = origin_y + FLOAT_MARGIN;
    let pos_x = (origin_x + (work_w - win_w) / 2.0 + offset)
        .clamp(min_x, (origin_x + work_w - win_w - FLOAT_MARGIN).max(min_x));
    let pos_y = (origin_y + (work_h - win_h) / 2.0 + offset)
        .clamp(min_y, (origin_y + work_h - win_h - FLOAT_MARGIN).max(min_y));

    let clip_id = payload.clip_id;
    let kind = payload.kind.clone();
    pin_payloads().lock_ok().insert(label.clone(), payload);

    let builder = WebviewWindowBuilder::new(app, &label, WebviewUrl::App("index.html".into()))
        .title("Halo 贴图")
        .inner_size(win_w, win_h)
        .position(pos_x, pos_y)
        .decorations(false)
        .transparent(true)
        .background_color(tauri::window::Color(0, 0, 0, 0))
        .shadow(true)
        .always_on_top(true)
        .skip_taskbar(true)
        .visible_on_all_workspaces(true)
        .accept_first_mouse(true)
        .resizable(false)
        .visible(true);

    let win = match builder.build() {
        Ok(win) => win,
        Err(err) => {
            remove_pin_payload(&label);
            return Err(format!("创建贴图窗口失败：{err}"));
        }
    };

    #[cfg(target_os = "macos")]
    {
        // 层级 4（高于普通浮动窗/系统设置贴合层 3，低于划词浮条 7 / 苹果翻译 9 / 托盘 25）
        set_window_level(&win, 4);
        allow_over_fullscreen(&win);
        order_front_regardless(&win);
        refresh_shadow(&win);
    }

    tracing::info!(
        label = %label,
        kind = %kind,
        clip_id,
        width = win_w,
        height = win_h,
        "已贴到屏幕"
    );
    Ok(label)
}

/// 打开一张新的悬浮贴图窗口，返回窗口 label。
pub fn open_pin_image_window(
    app: &AppHandle,
    clip_id: i64,
    path: String,
    width: u32,
    height: u32,
    source_app: Option<String>,
) -> Result<String, String> {
    let (_ox, _oy, work_w, work_h, scale) = pick_monitor_area(app);
    let (win_w, win_h) = compute_pin_size(width, height, scale, work_w, work_h);
    spawn_pin_window(
        app,
        PinImagePayload {
            clip_id,
            kind: "image".to_string(),
            path,
            text: None,
            source_app,
            width,
            height,
            initial_width: win_w,
            initial_height: win_h,
        },
    )
}

/// 打开一张悬浮文字便签窗口，返回窗口 label。
pub fn open_pin_text_window(
    app: &AppHandle,
    clip_id: i64,
    text: String,
    source_app: Option<String>,
) -> Result<String, String> {
    let (win_w, win_h) = compute_text_pin_size(&text);
    spawn_pin_window(
        app,
        PinImagePayload {
            clip_id,
            kind: "text".to_string(),
            path: String::new(),
            text: Some(text),
            source_app,
            width: win_w as u32,
            height: win_h as u32,
            initial_width: win_w,
            initial_height: win_h,
        },
    )
}

pub fn get_pin_payload(label: &str) -> Option<PinImagePayload> {
    pin_payloads().lock_ok().get(label).cloned()
}

pub fn remove_pin_payload(label: &str) {
    let removed = pin_payloads().lock_ok().remove(label);
    // 清理原生截图临时贴图文件（~/.halo/pins/shot_*.png），防止磁盘堆积
    if let Some(p) = removed {
        if p.clip_id == 0 && p.kind == "image" && !p.path.is_empty() {
            let path = std::path::Path::new(&p.path);
            let is_temp_shot = path
                .file_name()
                .and_then(|n| n.to_str())
                .map(|n| n.starts_with("shot_") && n.ends_with(".png"))
                .unwrap_or(false);
            if is_temp_shot {
                let _ = std::fs::remove_file(path);
            }
        }
    }
}

/// 关闭所有已打开的贴图/便签窗口。
pub fn close_all_pin_windows(app: &AppHandle) -> usize {
    let labels: Vec<String> = pin_payloads().lock_ok().keys().cloned().collect();
    let mut closed = 0usize;
    for label in labels {
        remove_pin_payload(&label);
        if let Some(win) = app.get_webview_window(&label) {
            if win.close().is_ok() {
                closed += 1;
            }
        }
    }
    closed
}

/// 围绕窗口当前中心点等比缩放贴图窗口，缩放后刷新圆角阴影。
pub fn resize_pin_window(window: &WebviewWindow, width: f64, height: f64) -> Result<(), String> {
    if !width.is_finite() || !height.is_finite() || width <= 0.0 || height <= 0.0 {
        return Err("贴图尺寸不合法".to_string());
    }
    if !window.label().starts_with(PIN_WINDOW_PREFIX) {
        return Err("仅贴图窗口支持缩放".to_string());
    }
    let scale = window.scale_factor().unwrap_or(1.0).max(1.0);
    let (max_w, max_h) = window
        .current_monitor()
        .ok()
        .flatten()
        .map(|m| {
            let ms = m.scale_factor().max(1.0);
            let work = m.work_area();
            (
                (work.size.width as f64 / ms * 0.92).max(240.0),
                (work.size.height as f64 / ms * 0.92).max(180.0),
            )
        })
        .unwrap_or((1600.0, 1000.0));

    let up = (100.0 / width).max(70.0 / height).max(1.0);
    let mut target_w = width * up;
    let mut target_h = height * up;
    let down = (max_w / target_w).min(max_h / target_h).min(1.0);
    target_w = (target_w * down).round();
    target_h = (target_h * down).round();

    if let (Ok(pos), Ok(size)) = (window.outer_position(), window.outer_size()) {
        let cur_x = pos.x as f64 / scale;
        let cur_y = pos.y as f64 / scale;
        let cur_w = size.width as f64 / scale;
        let cur_h = size.height as f64 / scale;
        let next_x = (cur_x + (cur_w - target_w) / 2.0).round();
        let next_y = (cur_y + (cur_h - target_h) / 2.0).round();
        let _ = window.set_position(Position::Logical(LogicalPosition::new(next_x, next_y)));
    }

    window
        .set_size(Size::Logical(LogicalSize::new(target_w, target_h)))
        .map_err(|err| format!("调整贴图尺寸失败：{err}"))?;
    refresh_shadow(window);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compute_pin_size_preserves_retina_1x_and_clamps_large() {
        let (w, h) = compute_pin_size(800, 600, 2.0, 1440.0, 900.0);
        assert_eq!((w, h), (400.0, 300.0));

        let (lw, lh) = compute_pin_size(4000, 3000, 2.0, 1440.0, 900.0);
        assert!(lw <= 1037.0 && lh <= 649.0);
        assert!((lw / lh - 4.0 / 3.0).abs() < 0.02);
    }

    #[test]
    fn compute_pin_size_enlarges_tiny_icons_proportionally() {
        let (w, h) = compute_pin_size(120, 80, 2.0, 1440.0, 900.0);
        assert_eq!((w, h), (180.0, 120.0));
    }

    #[test]
    fn compute_text_pin_size_clamps_reasonably() {
        let (w1, h1) = compute_text_pin_size("192.168.9.1");
        assert!(w1 >= 280.0 && h1 >= 130.0);
        let long = "这是一段很长的多行文本\n".repeat(40);
        let (w2, h2) = compute_text_pin_size(&long);
        assert!(w2 <= 520.0 && h2 <= 420.0);
    }
}
