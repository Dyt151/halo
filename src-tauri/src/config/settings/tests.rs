//! 配置迁移与默认值回归测试。

use super::*;

fn list(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| s.to_string()).collect()
}

/// 状态栏模块顺序：未知/重复 id 清掉。
#[test]
fn statusbar_normalize_filters_unknown_and_duplicates() {
    let mut sb = StatusBarConfig {
        sections: list(&["volume", "ghost", "battery", "volume", "network"]),
        ..StatusBarConfig::default()
    };
    sb.normalize();
    assert_eq!(sb.sections, list(&["volume", "battery", "network"]));
}

/// 旧配置没有 `statusbar` 字段时用默认值（图标开、六个已实现模块）。
#[test]
fn statusbar_defaults_when_field_missing() {
    let config: Config = serde_json::from_str("{}").expect("空配置可解析");
    assert!(config.statusbar.enabled);
    assert_eq!(
        config.statusbar.sections,
        list(&[
            "battery",
            "network",
            "bluetooth",
            "volume",
            "audio_input",
            "input_source"
        ])
    );
    assert_eq!(config.statusbar.glyph_center, "auto");
    assert!(config.statusbar.glyph_battery_ring);
    assert!(config.statusbar.glyph_battery_percent);
    assert!(config.statusbar.glyph_volume);
    assert_eq!(config.statusbar.glyph_volume_style, "arc");
    assert!(config.statusbar.glyph_colored);
    assert_eq!(config.statusbar.glyph_appearance, "auto");
    assert!(!config.statusbar.glyph_wifi_for_hotspot);
    assert!(!config.statusbar.glyph_wifi_for_ethernet);
    assert_eq!(
        config.statusbar.glyph_options().center,
        crate::core::statusbar::glyph::CenterMode::Auto
    );
}

/// 旧配置里只有 `glyph_volume_dots`：照样映射到新的 `glyph_volume`。
#[test]
fn statusbar_accepts_the_legacy_volume_dots_key() {
    let config: Config = serde_json::from_str(r#"{"statusbar":{"glyph_volume_dots":false}}"#)
        .expect("旧字段可解析");
    assert!(!config.statusbar.glyph_volume);
    assert!(!config.statusbar.glyph_options().volume);
}

#[test]
fn statusbar_normalize_fixes_unknown_glyph_center() {
    let mut config = StatusBarConfig {
        glyph_center: "unknown".to_string(),
        glyph_appearance: "midnight".to_string(),
        glyph_volume_style: "waves".to_string(),
        ..StatusBarConfig::default()
    };
    config.normalize();
    assert_eq!(config.glyph_center, "auto");
    assert_eq!(config.glyph_appearance, "auto");
    assert_eq!(config.glyph_volume_style, "arc");

    let mut config = StatusBarConfig {
        glyph_center: "bluetooth".to_string(),
        glyph_battery_ring: false,
        glyph_battery_percent: false,
        glyph_volume: false,
        glyph_volume_style: "dots".to_string(),
        glyph_wifi_for_hotspot: true,
        glyph_colored: false,
        glyph_appearance: "dark".to_string(),
        ..StatusBarConfig::default()
    };
    config.normalize();
    let options = config.glyph_options();
    assert_eq!(
        options.center,
        crate::core::statusbar::glyph::CenterMode::Bluetooth
    );
    assert!(!options.battery_ring);
    assert!(!options.battery_percent);
    assert!(!options.volume);
    assert_eq!(
        options.volume_style,
        crate::core::statusbar::glyph::VolumeStyle::Dots
    );
    assert!(options.wifi_for_hotspot);
    assert!(!options.wifi_for_sharing);
    assert!(!options.colored);
    assert_eq!(
        options.appearance,
        crate::core::statusbar::glyph::Appearance::Dark
    );
}

/// 存量旧配置里如果还留着已下线的 `ring` / `conversion` 字段，反序列化应静默忽略而不失败。
#[test]
fn legacy_ring_and_conversion_fields_are_ignored() {
    let config: Config = serde_json::from_str(
        r#"{"ring":{"option_tap":true},"conversion":{"presets":[]},"max_items":500}"#,
    )
    .expect("旧配置应能安全反序列化");
    assert_eq!(config.max_items, 500);
}
