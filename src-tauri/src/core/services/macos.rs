//! macOS 动作执行器：新建文件 / 打开终端。
//!
//! Finder 扩展、快捷键、环形盘都从这里落地，保证三条入口行为一致：
//! - 目标目录规则：选中文件夹取自己，选中文件取父目录，空白处用当前目录；
//! - 新建文件用 `create_new` 占位，绝不覆盖已有文件。

use std::fs;
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};
use std::process::Command;

use super::{
    format_paths_for_copy, notify, resolve_target_directory, terminal_cd_script, unique_file_path,
    ServiceAction,
};

/// 执行一次右键 / 扩展动作。
///
/// `selected` 是 Finder 选中项（可能为空，例如桌面空白处右键）；
/// `container` 是 Finder 当前目录，仅在 `selected` 为空时使用。
pub(super) fn run_action(action: ServiceAction, selected: &[PathBuf], container: Option<&Path>) {
    if action == ServiceAction::CopyPath {
        copy_paths_to_clipboard(selected, container);
        return;
    }

    let directory = resolve_target_directory(selected).or_else(|| {
        container
            .filter(|path| path.is_dir())
            .map(Path::to_path_buf)
    });

    let Some(directory) = directory else {
        tracing::warn!("动作「{}」：没有可用的目标目录", action.menu_title());
        notify("Halo", "未能识别要操作的文件夹");
        return;
    };

    tracing::info!(
        "Finder 动作「{}」：目标目录 {}",
        action.menu_title(),
        directory.display()
    );

    match action {
        ServiceAction::NewTextFile | ServiceAction::NewMarkdownFile => {
            create_and_open(action, &directory)
        }
        ServiceAction::CopyPath => unreachable!(),
        ServiceAction::OpenInTerminal => open_directory_in_terminal(&directory),
    }
}

/// 把选中文件/文件夹（或当前目录）的完整路径写入系统剪贴板。
fn copy_paths_to_clipboard(selected: &[PathBuf], container: Option<&Path>) {
    let Some(text) = format_paths_for_copy(selected, container) else {
        tracing::warn!("动作「复制路径」：没有可用的路径");
        notify("Halo", "未能识别要复制的路径");
        return;
    };
    let count = selected.len().max(1);
    match arboard::Clipboard::new().and_then(|mut cb| cb.set_text(text.clone())) {
        Ok(()) => {
            tracing::info!(count, path = %text, "已复制 Finder 路径到剪贴板");
            let summary = if count > 1 {
                format!("已复制 {count} 个路径")
            } else {
                format!("已复制路径：{text}")
            };
            notify("Halo", &summary);
        }
        Err(err) => {
            tracing::error!("写入剪贴板失败: {err}");
            notify("Halo", &format!("复制路径失败：{err}"));
        }
    }
}

/// 在目标目录创建文件并在访达中定位选中（不再强行弹 TextEdit 抢焦点）。
fn create_and_open(action: ServiceAction, directory: &Path) {
    match create_document(action, directory) {
        Ok(path) => {
            tracing::info!("已创建 {}", path.display());
            reveal_in_finder(&path);
        }
        Err(err) => {
            tracing::error!("创建文件失败: {err}");
            notify("Halo", &format!("创建文件失败：{err}"));
        }
    }
}

fn reveal_in_finder(path: &Path) {
    match Command::new("open").arg("-R").arg(path).status() {
        Ok(status) if status.success() => {
            tracing::debug!("已在访达定位 {}", path.display());
        }
        Ok(status) => tracing::warn!("`open -R` 退出码 {:?}", status.code()),
        Err(err) => tracing::error!("执行 `open -R` 失败: {err}"),
    }
}

/// 创建「未命名.<ext>」空文件。
///
/// 先 `create_new` 占位，避免 TOCTOU 覆盖同名文件；唯一名生成
/// 期间若被其它进程抢先创建，就重新取下一个名字。
fn create_document(action: ServiceAction, directory: &Path) -> io::Result<PathBuf> {
    let extension = action
        .file_extension()
        .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "该动作不创建文件"))?;

    for _ in 0..64 {
        let path = unique_file_path(directory, extension);
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
        {
            Ok(file) => {
                if let Err(err) = file.sync_all() {
                    drop(file);
                    let _ = fs::remove_file(&path);
                    return Err(err);
                }
                return Ok(path);
            }
            Err(err) if err.kind() == ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(err),
        }
    }

    Err(io::Error::new(
        ErrorKind::AlreadyExists,
        "目录里同名文件太多，无法生成新文件名",
    ))
}

/// 在 Terminal 中打开目标目录。
///
/// 优先直接走 `open -a Terminal <dir>`：由 LaunchServices 交给 Terminal 原生打开，
/// 不需要 AppleScript「自动化」TCC 权限，后台唤醒也不会被静默拦截。
/// 仅在 `open` 返回失败时回退到 AppleScript。
fn open_directory_in_terminal(directory: &Path) {
    match Command::new("open")
        .arg("-a")
        .arg("Terminal")
        .arg(directory)
        .status()
    {
        Ok(status) if status.success() => {
            tracing::info!("已通过 open -a Terminal 进入 {}", directory.display());
            return;
        }
        Ok(status) => {
            tracing::warn!(
                code = ?status.code(),
                dir = %directory.display(),
                "`open -a Terminal` 失败，回退 AppleScript"
            );
        }
        Err(err) => {
            tracing::warn!("执行 `open -a Terminal` 失败: {err}，回退 AppleScript");
        }
    }

    let script = match super::try_terminal_cd_script(directory) {
        Ok(s) => s,
        Err(reason) => {
            tracing::warn!(dir = %directory.display(), "{reason}");
            notify("Halo", &reason);
            return;
        }
    };
    match Command::new("osascript").arg("-e").arg(&script).status() {
        Ok(status) if status.success() => {
            tracing::info!(
                "已通过 AppleScript 在 Terminal 进入 {}",
                directory.display()
            );
        }
        Ok(status) => {
            tracing::warn!("osascript 退出码 {:?}", status.code());
            notify("Halo", "无法打开终端，请检查系统设置中的自动化权限");
        }
        Err(err) => {
            tracing::error!("执行 osascript 失败: {err}");
            notify("Halo", &format!("打开终端失败：{err}"));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("halo-services-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create scratch dir");
        dir
    }

    #[test]
    fn text_documents_are_empty_but_created() {
        let dir = scratch_dir("text");
        let txt = create_document(ServiceAction::NewTextFile, &dir).expect("create txt");
        let md = create_document(ServiceAction::NewMarkdownFile, &dir).expect("create md");
        assert_eq!(
            txt.file_name().and_then(|name| name.to_str()),
            Some("未命名.txt")
        );
        assert_eq!(
            md.file_name().and_then(|name| name.to_str()),
            Some("未命名.md")
        );
        assert_eq!(fs::metadata(&txt).expect("txt metadata").len(), 0);
        assert_eq!(fs::metadata(&md).expect("md metadata").len(), 0);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn create_document_rejects_non_file_actions() {
        let dir = scratch_dir("invalid");
        let err = create_document(ServiceAction::OpenInTerminal, &dir).expect_err("must reject");
        assert_eq!(err.kind(), ErrorKind::InvalidInput);
        let _ = fs::remove_dir_all(&dir);
    }
}
