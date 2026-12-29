//! 敏感内容识别（启发式规则，P1 架构预留，P0 提供基础规则）。

use serde::Serialize;

use super::clipboard::types::{hash_content, ClipContent};
use crate::config::settings::SensitivityPolicy;

/// 敏感内容检测结果。
#[derive(Debug, Clone, Serialize)]
pub struct SensitivityResult {
    pub sensitive: bool,
    pub reason: Option<String>,
}

impl SensitivityResult {
    pub fn clean() -> Self {
        Self {
            sensitive: false,
            reason: None,
        }
    }

    pub fn flagged(reason: impl Into<String>) -> Self {
        Self {
            sensitive: true,
            reason: Some(reason.into()),
        }
    }
}

/// 敏感内容检测器（启发式规则）。
#[derive(Clone)]
pub struct SensitivityDetector;

impl SensitivityDetector {
    pub fn new() -> Self {
        Self
    }

    /// 检测文本是否为密码/token 类敏感内容。
    pub fn detect(&self, content: &ClipContent) -> SensitivityResult {
        match content {
            ClipContent::Text(text) => Self::detect_text(text),
            ClipContent::Html(html) => Self::detect_text(html),
            // 图片/文件默认为非敏感（P1 可扩展）。
            ClipContent::Image { .. } | ClipContent::Files(_) => SensitivityResult::clean(),
        }
    }

    fn detect_text(text: &str) -> SensitivityResult {
        let trimmed = text.trim();
        if trimmed.is_empty() || trimmed.len() > 64 * 1024 {
            return SensitivityResult::clean();
        }
        let lower = trimmed.to_lowercase();

        // 1. 高置信度密钥/私钥/令牌特征（不受 400 字节上限限制，确保 2048/4096-bit PEM 私钥、SSH 公私钥、长 JWT 都能检出）。
        if lower.contains("-----begin ") && lower.contains("private key-----") {
            return SensitivityResult::flagged("matched pattern: pem private key");
        }
        const STRONG_PREFIXES: &[&str] = &[
            "ghp_",
            "gho_",
            "ghs_",
            "ghu_",
            "github_pat_", // GitHub token
            "xoxb-",
            "xoxp-",
            "xoxa-",
            "xoxr-", // Slack token
            "ssh-rsa ",
            "ssh-ed25519 ",
            "ssh-dss ",
            "-----begin openssh private key-----",
            "-----begin pgp private key block-----",
        ];
        for prefix in STRONG_PREFIXES {
            if lower.contains(prefix) {
                return SensitivityResult::flagged(format!("matched pattern: {prefix}"));
            }
        }
        // AWS Access Key ID: AKIA/ASIA + 16 位大写字母数字。
        if has_aws_access_key(trimmed) {
            return SensitivityResult::flagged("matched pattern: aws access key");
        }
        // OpenAI / 常见 `sk-` API Key（要求后接足够长度的 token 字符，避免误伤普通连字符词）。
        if has_sk_api_key(trimmed) {
            return SensitivityResult::flagged("matched pattern: sk- api key");
        }
        // JWT（三段 base64url 且以 `eyJ` 开头，允许超过 400 字节的 OIDC/OAuth token）。
        if looks_like_jwt(trimmed) {
            return SensitivityResult::flagged("matched pattern: jwt");
        }

        // 2. 结构化凭据键值对（`key=value` / `key: value` / `key：value`），避免用裸词 contains 误杀
        //    普通日常文本与命令（如 `pwd`、`Forgot password`、`JWT token 文档`）。
        if trimmed.len() <= 2048 {
            for line in trimmed.lines().take(30) {
                let Some((k, v)) = split_pair(line) else {
                    continue;
                };
                let k = k.trim().to_lowercase();
                let v = v.trim();
                // 键名过长通常是自然语言句子（含冒号），不是配置文件或凭据项。
                if k.is_empty() || k.len() > 40 || v.is_empty() {
                    continue;
                }
                let key_hit = [
                    "password",
                    "passwd",
                    "pwd",
                    "secret",
                    "token",
                    "api_key",
                    "apikey",
                    "access_key",
                    "private_key",
                    "密码",
                    "口令",
                    "密钥",
                    "令牌",
                    "私钥",
                ]
                .iter()
                .any(|kw| k.contains(kw));
                if key_hit {
                    return SensitivityResult::flagged(format!("credential pair: {k}=..."));
                }
            }
        }

        SensitivityResult::clean()
    }
}

fn has_aws_access_key(text: &str) -> bool {
    let bytes = text.as_bytes();
    if bytes.len() < 20 {
        return false;
    }
    for i in 0..=bytes.len() - 20 {
        if (&bytes[i..i + 4] == b"AKIA" || &bytes[i..i + 4] == b"ASIA")
            && bytes[i + 4..i + 20]
                .iter()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
        {
            return true;
        }
    }
    false
}

fn has_sk_api_key(text: &str) -> bool {
    text.split_whitespace().any(|tok| {
        let cleaned = tok.trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';' | ')' | '('));
        if let Some(rest) = cleaned.strip_prefix("sk-") {
            rest.len() >= 20
                && rest
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        } else {
            false
        }
    })
}

fn looks_like_jwt(text: &str) -> bool {
    text.split_whitespace().any(|tok| {
        let cleaned = tok.trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';'));
        if !cleaned.starts_with("eyJ") || cleaned.len() < 36 {
            return false;
        }
        let mut parts = cleaned.split('.');
        let (Some(a), Some(b), Some(c), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return false;
        };
        let is_b64url = |s: &str| {
            s.len() >= 8
                && s.bytes()
                    .all(|ch| ch.is_ascii_alphanumeric() || ch == b'-' || ch == b'_' || ch == b'=')
        };
        is_b64url(a) && is_b64url(b) && is_b64url(c)
    })
}

/// 按优先级切分 `key=value` / `key：value` / `key: value`。
fn split_pair(line: &str) -> Option<(&str, &str)> {
    line.split_once('=')
        .or_else(|| line.split_once('：'))
        .or_else(|| line.split_once(':'))
}

impl Default for SensitivityDetector {
    fn default() -> Self {
        Self::new()
    }
}

/// 按策略处理一条内容，返回 `(是否敏感, 最终入库内容)`。
///
/// 这是「敏感内容到底怎么落地」的**唯一出口**：剪贴板捕获与历史迁移都必须
/// 走这里。迁移入口曾自己写 `sensitive: false` 然后直接插入，于是 iCopy 里的
/// 密码会绕过脱敏明文入库，还会因为「非敏感」而被同步到云端。
///
/// `None` 表示按策略丢弃（`Ignore`）。`Mask`（默认）把敏感内容脱敏后入库：
/// 启发式规则有误报，静默丢条的代价大于多一个 `sensitive` 标记，而明文落盘的
/// 代价又比两者都大。`Flag` 保留原样入库（仅打标记），需用户显式选择。
pub fn apply(
    detector: &SensitivityDetector,
    policy: SensitivityPolicy,
    content: ClipContent,
) -> Option<(bool, ClipContent)> {
    let flagged = detector.detect(&content).sensitive;
    match (policy, flagged) {
        (SensitivityPolicy::Ignore, true) => None,
        (SensitivityPolicy::Mask, true) => Some((true, mask(&content))),
        (SensitivityPolicy::Encrypt, true) => {
            if let Some(encrypted) = encrypt_content(&content) {
                Some((true, encrypted))
            } else {
                // 钥匙串不可用时安全降级为脱敏，绝不明文落盘。
                tracing::warn!("钥匙串主密钥不可用，本条敏感内容已降级为脱敏");
                Some((true, mask(&content)))
            }
        }
        // Flag 与所有非敏感内容：原样入库，`sensitive` 只作标记。
        _ => Some((flagged, content)),
    }
}

/// 本地加密内容前缀（存进 `ClipContent::Text`，预览与索引绝不暴露明文）。
pub const ENCRYPTED_PREFIX: &str = "halo-enc:v1:";

/// 判断内容是否为本地加密封装。
pub fn is_encrypted(content: &ClipContent) -> bool {
    matches!(content, ClipContent::Text(s) if s.starts_with(ENCRYPTED_PREFIX))
}

/// 用给定 32 字节密钥对 `ClipContent` 做 ChaCha20-Poly1305 AEAD 加密。
pub fn encrypt_with_key(content: &ClipContent, key: &[u8; 32]) -> Result<ClipContent, String> {
    use base64::Engine;
    use chacha20poly1305::aead::{Aead, AeadCore, OsRng};
    use chacha20poly1305::{ChaCha20Poly1305, KeyInit};

    let plaintext = serde_json::to_vec(content).map_err(|e| e.to_string())?;
    let cipher = ChaCha20Poly1305::new(key.into());
    let nonce = ChaCha20Poly1305::generate_nonce(&mut OsRng);
    let ciphertext = cipher
        .encrypt(&nonce, plaintext.as_slice())
        .map_err(|_| "加密敏感内容失败".to_string())?;
    let mut payload = Vec::with_capacity(nonce.len() + ciphertext.len());
    payload.extend_from_slice(nonce.as_slice());
    payload.extend_from_slice(&ciphertext);
    let encoded = base64::engine::general_purpose::STANDARD.encode(payload);
    Ok(ClipContent::Text(format!("{ENCRYPTED_PREFIX}{encoded}")))
}

/// 用给定 32 字节密钥解密 `ClipContent`；非加密内容原样返回。
pub fn decrypt_with_key(content: &ClipContent, key: &[u8; 32]) -> Result<ClipContent, String> {
    use base64::Engine;
    use chacha20poly1305::aead::Aead;
    use chacha20poly1305::{ChaCha20Poly1305, KeyInit, Nonce};

    let ClipContent::Text(raw) = content else {
        return Ok(content.clone());
    };
    let Some(b64) = raw.strip_prefix(ENCRYPTED_PREFIX) else {
        return Ok(content.clone());
    };
    let payload = base64::engine::general_purpose::STANDARD
        .decode(b64)
        .map_err(|_| "加密内容格式损坏".to_string())?;
    if payload.len() <= 12 {
        return Err("加密内容长度异常".to_string());
    }
    let (nonce_bytes, ct) = payload.split_at(12);
    let cipher = ChaCha20Poly1305::new(key.into());
    let plaintext = cipher
        .decrypt(Nonce::from_slice(nonce_bytes), ct)
        .map_err(|_| "解密敏感内容失败（主密钥不匹配或内容被篡改）".to_string())?;
    serde_json::from_slice(&plaintext).map_err(|e| e.to_string())
}

/// 使用系统钥匙串主密钥加密内容；钥匙串不可用时返回 `None`。
pub fn encrypt_content(content: &ClipContent) -> Option<ClipContent> {
    let key = crate::secrets::local_master_key()?;
    encrypt_with_key(content, &key).ok()
}

/// 使用系统钥匙串主密钥解密内容（非加密内容直接原样返回）。
pub fn decrypt_content(content: &ClipContent) -> Result<ClipContent, String> {
    if !is_encrypted(content) {
        return Ok(content.clone());
    }
    let key = crate::secrets::local_master_key()
        .ok_or_else(|| "无法读取钥匙串主密钥，无法解密敏感内容".to_string())?;
    decrypt_with_key(content, &key)
}

/// 脱敏：用**原文 hash 的短前缀**代替内容。
///
/// 不能所有敏感内容都写同一个占位串：条目按 hash 去重，那样连着复制两个
/// 不同的密码只会剩一条，用户会以为「后面的密码没记住」。短前缀不含原文，
/// 但能让不同密码落成不同条目。
pub fn mask(content: &ClipContent) -> ClipContent {
    let digest = hash_content(content);
    ClipContent::Text(format!("[敏感内容已脱敏 {}]", &digest[..8]))
}
