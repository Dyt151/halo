fn main() {
    // 「立即充满电」要调 PowerUI 私有框架，走 Status Trio 的 Objective-C 桥：
    // Rust 直接向私有类发消息太容易踩 ABI，编成静态库由 C 门面统一收口。
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=native/powerui");
        cc::Build::new()
            .file("native/powerui/PowerUIPrivateAPI.m")
            .file("native/powerui/halo_powerui_shim.m")
            .include("native/powerui")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wno-nullability-completeness")
            .compile("halo_powerui");
        println!("cargo:rustc-link-lib=framework=Foundation");

        // 剪贴板图片文字识别：走 macOS 原生 Vision 框架（离线、中英文、零额外体积）。
        println!("cargo:rerun-if-changed=native/ocr");
        cc::Build::new()
            .file("native/ocr/halo_vision_ocr.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wno-nullability-completeness")
            .compile("halo_vision_ocr");
        println!("cargo:rustc-link-lib=framework=Vision");

        // macOS 26+ 原生液态玻璃桥（NSGlassEffectView，低版本自动回退）。
        println!("cargo:rerun-if-changed=native/glass");
        cc::Build::new()
            .file("native/glass/halo_glass_shim.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wno-nullability-completeness")
            .compile("halo_glass");
        println!("cargo:rustc-link-lib=framework=AppKit");

        // 刘海功能组：拖窗分屏岛（仿 Wins）+ 拖文件暂存架/隔空投送/连续互通相机（仿 NotchDrop）+ 系统设置二次切回自愈 + iCloud FSEvents 监听。
        println!("cargo:rerun-if-changed=native/snap");
        cc::Build::new()
            .file("native/snap/halo_snap_island.m")
            .file("native/snap/halo_notch_shelf.m")
            .file("native/snap/halo_prefpane_heal.m")
            .file("native/snap/halo_icloud_watch.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wno-nullability-completeness")
            .compile("halo_snap");
        println!("cargo:rustc-link-lib=framework=CoreServices");
        println!("cargo:rustc-link-lib=framework=Security");

        // 截图与划词 AI 浮条（微信样式原生截图 + 仿 ima 划词 + Gemini 纯后台悬浮回答小窗）。
        // 与其余原生库统一使用 13.0 deployment target，并通过弱链接 ScreenCaptureKit + 运行时 @available(macOS 14.0, *) 保护兼容 macOS 13。
        println!("cargo:rerun-if-changed=native/capture");
        cc::Build::new()
            .file("native/capture/halo_screenshot.m")
            .file("native/capture/halo_selection_bar.m")
            .file("native/capture/halo_ai_popup.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .flag("-Wno-nullability-completeness")
            .compile("halo_capture");
        println!("cargo:rustc-link-arg=-Wl,-weak_framework,ScreenCaptureKit");
        println!("cargo:rustc-link-lib=framework=QuartzCore");
        println!("cargo:rustc-link-lib=framework=ImageIO");
        println!("cargo:rustc-link-lib=framework=ApplicationServices");
    }

    tauri_build::build()
}
