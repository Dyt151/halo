//! sidecar 进程管理 + JSON-RPC 2.0 over stdio。

use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex as StdMutex;
use std::time::Duration;

use crate::lock_ext::LockExt;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::Mutex;

/// 一个 sidecar 模块子进程句柄。
pub struct SidecarHandle {
    child: StdMutex<Child>,
    stdin: Mutex<ChildStdin>,
    stdout: Mutex<BufReader<ChildStdout>>,
    next_id: AtomicU64,
}

impl SidecarHandle {
    /// 启动 sidecar 进程（stdin/stdout 走 JSON-RPC）。
    pub async fn spawn(program: &Path, args: &[String]) -> Result<Self, String> {
        let mut child = Command::new(program)
            .args(args)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .map_err(|e| format!("failed to spawn sidecar: {e}"))?;
        let stdin = child.stdin.take().ok_or("sidecar stdin unavailable")?;
        let stdout = child.stdout.take().ok_or("sidecar stdout unavailable")?;
        Ok(Self {
            child: StdMutex::new(child),
            stdin: Mutex::new(stdin),
            stdout: Mutex::new(BufReader::new(stdout)),
            next_id: AtomicU64::new(1),
        })
    }

    /// 发送一条 JSON-RPC 请求并等待匹配 id 的响应（防止并发或超时后响应错位）。
    pub async fn request(&self, method: &str, params: Value) -> Result<Value, String> {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let req = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
        let line = format!(
            "{}\n",
            serde_json::to_string(&req).map_err(|e| e.to_string())?
        );

        // 串行化写入与读取，避免并发调用时响应帧互串。
        let mut stdout = self.stdout.lock().await;
        {
            let mut stdin = self.stdin.lock().await;
            stdin
                .write_all(line.as_bytes())
                .await
                .map_err(|e| e.to_string())?;
            stdin.flush().await.map_err(|e| e.to_string())?;
        }

        let resp = tokio::time::timeout(Duration::from_secs(10), async {
            for _ in 0..32 {
                let mut buf = String::new();
                let n = stdout
                    .read_line(&mut buf)
                    .await
                    .map_err(|e| e.to_string())?;
                if n == 0 {
                    return Err("module process closed stdout".to_string());
                }
                let trimmed = buf.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let val: Value = serde_json::from_str(trimmed)
                    .map_err(|e| format!("bad module response: {e}"))?;
                // 跳过过期响应或无 id 的通知帧，直到收到匹配本次请求的响应。
                if val.get("id").and_then(|v| v.as_u64()) == Some(id) {
                    return Ok(val);
                }
            }
            Err("too many unmatched module responses".to_string())
        })
        .await
        .map_err(|_| "module response timeout".to_string())??;

        if let Some(err) = resp.get("error") {
            return Err(err.to_string());
        }
        Ok(resp.get("result").cloned().unwrap_or(Value::Null))
    }

    /// 进程是否仍在运行。
    pub fn is_alive(&self) -> bool {
        matches!(self.child.lock_ok().try_wait(), Ok(None))
    }

    /// 终止进程。
    pub fn kill(&self) {
        if let Ok(mut child) = self.child.lock() {
            let _ = child.start_kill();
        }
    }
}
