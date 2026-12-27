//! 本地图片文字识别（macOS Vision 框架，离线免费）。

/// 识别本地图片里的中英文文字；无文字、文件不存在或非 macOS 返回 `None`。
#[cfg(target_os = "macos")]
pub fn recognize_file(path: &str) -> Option<String> {
    use std::ffi::{CStr, CString};
    use std::os::raw::c_char;

    extern "C" {
        fn halo_ocr_recognize_file(path_utf8: *const c_char) -> *mut c_char;
        fn halo_ocr_free(ptr: *mut c_char);
    }

    if path.is_empty() || !std::path::Path::new(path).is_file() {
        return None;
    }
    let c_path = CString::new(path).ok()?;
    let raw = unsafe { halo_ocr_recognize_file(c_path.as_ptr()) };
    if raw.is_null() {
        return None;
    }
    let text = unsafe { CStr::from_ptr(raw) }
        .to_string_lossy()
        .trim()
        .to_string();
    unsafe { halo_ocr_free(raw) };
    if text.is_empty() {
        None
    } else {
        Some(text)
    }
}

#[cfg(not(target_os = "macos"))]
pub fn recognize_file(_path: &str) -> Option<String> {
    None
}
