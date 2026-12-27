//! 剪贴板面板布局与定位。

use super::*;

/// 按配置应用面板高度百分比（`board_height_scale`）与出现位置（`board_position`）。
///
/// 坐标一律以**当前显示器**为基准（副屏原点不为 0，不减原点会把面板推到屏外）：
/// 贴底停靠用完整屏幕矩形（要压住程序坞），其余两种用工作区矩形 + [`panel_width`]。
pub(super) fn apply_panel_layout(window: &WebviewWindow, config: &Config) {
    // 按光标选屏：热键是在用户正在看的那块屏上按下的，隐藏中的面板仍停在旧屏，
    // 用 `current_monitor()` 会把它唤到另一台显示器上。
    let Some(monitor) = monitor_at_cursor(window) else {
        return;
    };
    let scale = monitor.scale_factor().max(1.0);
    let work = monitor.work_area();
    let origin_x = work.position.x as f64 / scale;
    let origin_y = work.position.y as f64 / scale;
    let avail_width = work.size.width as f64 / scale;
    let avail_height = work.size.height as f64 / scale;
    // 屏幕物理范围（含程序坞占用区）。贴底停靠按它算，保持面板原地不动：
    // 程序坞盖住面板靠窗口层级压过去，而不是把面板往上挪。
    let screen_pos = monitor.position();
    let screen_size = monitor.size();
    let screen_x = screen_pos.x as f64 / scale;
    let screen_y = screen_pos.y as f64 / scale;
    let screen_width = screen_size.width as f64 / scale;
    let screen_height = screen_size.height as f64 / scale;

    // 面板高度 = 屏幕可用高度的 board_height_scale%，上下限保证可用性。
    // 下限 220：默认行列表的固定 chrome 是 40 工具栏 + 30 标签行 + 24 状态栏，
    // 220 仍能放下约 2.8 行；再低就连三行历史都看不到。
    let max_height = (avail_height - PANEL_MARGIN * 2.0).max(220.0);
    let height = (avail_height * config.board_height_scale.clamp(10, 60) as f64 / 100.0)
        .round()
        .max(220.0)
        .min(max_height);
    let width = panel_width(avail_width);

    let centered_x = origin_x + (avail_width - width) / 2.0;
    let centered_y = origin_y + (avail_height - height) / 2.0;

    let (x, y, w) = match config.board_position.as_str() {
        // 贴底停靠：横向铺满屏幕，下边缘贴屏幕物理底边（原位置，不要挪）。
        // 程序坞露在桌面上时确实会压到这里，但那由窗口层级解决：面板在
        // reveal 时被抬到 NSStatusWindowLevel(25)，高于程序坞的 20。
        "bottom" => (screen_x, screen_y + screen_height - height, screen_width),
        // 屏幕居中。
        "screen" => (centered_x, centered_y, width),
        _ => {
            // follow_cursor：左边缘对齐光标、下方 8pt；越界则回收到工作区内。
            match cursor_logical_position(window) {
                Some((cx, cy)) => (
                    cx.clamp(origin_x, origin_x + (avail_width - width).max(0.0)),
                    (cy + 8.0).clamp(origin_y, origin_y + (avail_height - height).max(0.0)),
                    width,
                ),
                None => (centered_x, centered_y, width),
            }
        }
    };

    let _ = window.set_size(Size::Logical(LogicalSize::new(w, height)));
    let _ = window.set_position(Position::Logical(LogicalPosition::new(x, y)));
}

/// 面板宽度（居中类布局用）：工作区的 60%，收敛到 [`PANEL_MAX_WIDTH`]，
/// 且始终留出 [`PANEL_MARGIN`] 边距。贴底停靠不用这个宽度，直接占满整屏。
fn panel_width(avail_width: f64) -> f64 {
    let usable = (avail_width - PANEL_MARGIN * 2.0).max(240.0);
    (avail_width * 0.6)
        .clamp(240.0, PANEL_MAX_WIDTH)
        .min(usable)
}
