//! 敏感凭据存储（macOS 钥匙串）。
//!
//! 评审 S6：WebDAV 的登录密码此前直接写在 `config.json` 明文中，任何能读到
//! 用户主目录的进程/备份都能拿走。这里改为存进系统钥匙串，`config.json` 里
//! 只保留 URL / 用户名 / 「是否已存密钥」的布尔标记。
//!
//! 实现走 `/usr/bin/security` 命令行而不是 Security.framework FFI：钥匙串
//! 读写是低频操作（保存设置时一次、同步时一次），进程启动开销可以忽略，
//! 但省掉了 CFDictionary 的手工构造与释放，出问题的面小得多。

use std::io::Write;
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};

use base64::Engine;

use crate::config::settings::SyncConfig;

/// 钥匙串 service 名（钥匙串访问.app 里显示的条目名）。
const SERVICE: &str = "Halo";
/// 改名前的 service 名：存量密码还在这条下面，读到后顺手搬到 `Halo` 并删除旧条目。
const LEGACY_SERVICE: &str = "ClipBase";
/// WebDAV 密码的 account 名。
const ACCOUNT_WEBDAV: &str = "webdav-password";
/// 端到端加密口令的 account 名（同为敏感信息，一并入钥匙串）。
const ACCOUNT_PASSPHRASE: &str = "sync-passphrase";
/// 本地敏感剪贴板加密主密钥（32 字节随机数，base64 存钥匙串）。
const ACCOUNT_LOCAL_MASTER_KEY: &str = "local-clip-master-key";
/// 纯 ASCII Base64 编码前缀：规避 `/usr/bin/security` 对非 ASCII 密码按 hex 输出的损坏问题，
/// 同时允许安全地通过 `security -i` 标准输入写入而不经过命令行 argv。
const ENCODED_PREFIX: &str = "halo-b64:";

#[derive(Debug, PartialEq, Eq)]
enum ReadOutcome {
    Found(String),
    NotFound,
    Error(String),
}

fn encode_secret(value: &str) -> String {
    format!(
        "{ENCODED_PREFIX}{}",
        base64::engine::general_purpose::STANDARD.encode(value.as_bytes())
    )
}

fn decode_secret(raw: &str) -> String {
    if let Some(b64) = raw.strip_prefix(ENCODED_PREFIX) {
        if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(b64.trim()) {
            if let Ok(text) = String::from_utf8(bytes) {
                return text;
            }
        }
    }
    raw.to_string()
}

fn is_not_found_stderr(stderr: &str) -> bool {
    stderr.contains("could not be found")
        || stderr.contains("The specified item could not be found")
        || stderr.contains("errSecItemNotFound")
}

/// 写入（覆盖）一条通用密码。
///
/// 通过 `security -i` 交互标准输入写入，避免密码暴露在进程 `argv` (`ps`)，
/// 并用 `halo-b64:` 封装为纯 ASCII，规避非 ASCII 口令被 `security` 转成 hex 的问题。
pub fn store(account: &str, value: &str) -> Result<(), String> {
    if account
        .chars()
        .any(|c| c.is_whitespace() || c.is_control() || c == '"')
    {
        return Err("非法钥匙串 account 名称".to_string());
    }
    let encoded = encode_secret(value);
    let mut child = Command::new("/usr/bin/security")
        .arg("-i")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("无法调用钥匙串: {e}"))?;

    if let Some(mut stdin) = child.stdin.take() {
        let cmd =
            format!("add-generic-password -s \"{SERVICE}\" -a \"{account}\" -w \"{encoded}\" -U\n");
        stdin
            .write_all(cmd.as_bytes())
            .map_err(|e| format!("写入钥匙串命令失败: {e}"))?;
    }

    let output = child
        .wait_with_output()
        .map_err(|e| format!("等待钥匙串写入失败: {e}"))?;
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    if output.status.success() && !stderr.contains("security:") {
        Ok(())
    } else {
        Err(if stderr.is_empty() {
            "写入钥匙串失败".to_string()
        } else {
            stderr
        })
    }
}

/// 读取一条通用密码（区分「确实不存在」与「钥匙串锁定/拒权等错误」）。
fn load_outcome(account: &str) -> ReadOutcome {
    match read_outcome(SERVICE, account) {
        ReadOutcome::Found(v) => ReadOutcome::Found(v),
        ReadOutcome::Error(e) => ReadOutcome::Error(e),
        ReadOutcome::NotFound => match read_outcome(LEGACY_SERVICE, account) {
            ReadOutcome::Found(v) => {
                // 改名迁移后立刻删除旧 service 条目，避免后续 delete() 时旧密码复活。
                if store(account, &v).is_ok() {
                    let _ = delete_in_service(LEGACY_SERVICE, account);
                }
                ReadOutcome::Found(v)
            }
            other => other,
        },
    }
}

/// 读取一条通用密码；条目不存在或读取失败返回 `None`。
pub fn load(account: &str) -> Option<String> {
    match load_outcome(account) {
        ReadOutcome::Found(v) => Some(v),
        ReadOutcome::NotFound | ReadOutcome::Error(_) => None,
    }
}

fn read_outcome(service: &str, account: &str) -> ReadOutcome {
    let output = match Command::new("/usr/bin/security")
        .args(["find-generic-password", "-s", service, "-a", account, "-w"])
        .output()
    {
        Ok(o) => o,
        Err(e) => return ReadOutcome::Error(format!("无法调用钥匙串: {e}")),
    };
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        if is_not_found_stderr(&stderr) {
            return ReadOutcome::NotFound;
        }
        return ReadOutcome::Error(if stderr.is_empty() {
            format!("钥匙串退出码 {:?}", output.status.code())
        } else {
            stderr
        });
    }
    let raw = String::from_utf8_lossy(&output.stdout)
        .trim_end_matches(&['\r', '\n'][..])
        .to_string();
    let value = decode_secret(&raw);
    if value.is_empty() {
        ReadOutcome::NotFound
    } else {
        ReadOutcome::Found(value)
    }
}

fn delete_in_service(service: &str, account: &str) -> Result<(), String> {
    let output = Command::new("/usr/bin/security")
        .args(["delete-generic-password", "-s", service, "-a", account])
        .output()
        .map_err(|e| format!("无法调用钥匙串: {e}"))?;
    if output.status.success() {
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&output.stderr);
    // 条目本来就不存在按幂等处理，不算失败。
    if is_not_found_stderr(&stderr) {
        Ok(())
    } else {
        Err(stderr.trim().to_string())
    }
}

/// 删除一条通用密码（同步清理新旧 service，防止旧条目复活）。
pub fn delete(account: &str) -> Result<(), String> {
    let primary = delete_in_service(SERVICE, account);
    let legacy = delete_in_service(LEGACY_SERVICE, account);
    primary.and(legacy)
}

/// 有没有存过 WebDAV 密码。
pub fn has_webdav_password() -> bool {
    load(ACCOUNT_WEBDAV).is_some()
}

/// 把密码写进钥匙串。空字符串表示「删除」。
pub fn set_webdav_password(password: &str) -> Result<(), String> {
    if password.is_empty() {
        delete(ACCOUNT_WEBDAV)
    } else {
        store(ACCOUNT_WEBDAV, password)
    }
}

/// 读取 WebDAV 密码。
pub fn webdav_password() -> Option<String> {
    load(ACCOUNT_WEBDAV)
}

/// 写/删端到端加密口令。空字符串表示「删除」。
pub fn set_sync_passphrase(passphrase: &str) -> Result<(), String> {
    if passphrase.is_empty() {
        delete(ACCOUNT_PASSPHRASE)
    } else {
        store(ACCOUNT_PASSPHRASE, passphrase)
    }
}

/// 有没有存过端到端加密口令（清单 8：界面需要区分「已存入钥匙串」与「未设置」）。
pub fn has_sync_passphrase() -> bool {
    load(ACCOUNT_PASSPHRASE).is_some()
}

/// 读取端到端加密口令。
fn sync_passphrase() -> Option<String> {
    load(ACCOUNT_PASSPHRASE)
}

/// 同步前把钥匙串里的凭据补进内存中的配置副本。
///
/// 只在 `config.json` 对应字段为空时补：这样「用户刚在界面上输入、还没
/// 保存」的即时测试仍然用界面上的值。
pub fn hydrate_sync(sync: &mut SyncConfig) {
    if sync.credentials.password.is_empty() {
        if let Some(pw) = webdav_password() {
            sync.credentials.password = pw;
        }
    }
    if sync.passphrase.is_empty() {
        if let Some(pp) = sync_passphrase() {
            sync.passphrase = pp;
        }
    }
}

/// 获取（或仅在确认「钥匙串内确实不存在」时首次生成并写入）本地敏感内容加密主密钥（32 字节）。
///
/// - 仅在成功读取到有效密钥后缓存；若钥匙串临时锁定或授权失败，绝不生成新密钥覆盖旧条目，
///   也不永久缓存 `None`，待用户解锁钥匙串后可自动恢复。
pub fn local_master_key() -> Option<[u8; 32]> {
    use chacha20poly1305::aead::OsRng;
    use chacha20poly1305::KeyInit;

    static CACHED: OnceLock<Mutex<Option<[u8; 32]>>> = OnceLock::new();
    let mutex = CACHED.get_or_init(|| Mutex::new(None));
    let mut guard = mutex.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(key) = *guard {
        return Some(key);
    }

    match load_outcome(ACCOUNT_LOCAL_MASTER_KEY) {
        ReadOutcome::Found(encoded) => {
            if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(encoded.trim()) {
                if bytes.len() == 32 {
                    let mut key = [0u8; 32];
                    key.copy_from_slice(&bytes);
                    *guard = Some(key);
                    return Some(key);
                }
            }
            // 已有条目但内容损坏：不要静默覆盖，降级为脱敏并告警，由用户排查。
            tracing::error!("钥匙串中的本地加密主密钥格式异常，已拒绝覆盖并降级为脱敏");
            None
        }
        ReadOutcome::Error(err) => {
            // 钥匙串锁定 / ACL 拒权 / 临时错误：绝不能用 `-U` 覆盖已有密钥！
            tracing::warn!("读取钥匙串主密钥暂时失败（不会覆盖旧密钥），本次降级为脱敏：{err}");
            None
        }
        ReadOutcome::NotFound => {
            let generated = chacha20poly1305::ChaCha20Poly1305::generate_key(&mut OsRng);
            let mut key = [0u8; 32];
            key.copy_from_slice(&generated);
            let encoded = base64::engine::general_purpose::STANDARD.encode(key);
            if let Err(e) = store(ACCOUNT_LOCAL_MASTER_KEY, &encoded) {
                tracing::warn!("无法把本地加密主密钥存入钥匙串，将降级为脱敏：{e}");
                return None;
            }
            *guard = Some(key);
            Some(key)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secret_encoding_roundtrips_unicode_and_legacy_plaintext() {
        let unicode = "中文口令!\n带空格 和 \"引号\" 🔑";
        let encoded = encode_secret(unicode);
        assert!(encoded.starts_with(ENCODED_PREFIX));
        assert!(encoded.is_ascii());
        assert_eq!(decode_secret(&encoded), unicode);
        // 兼容旧版明文条目
        assert_eq!(decode_secret("legacy-plain-secret"), "legacy-plain-secret");
    }
}
