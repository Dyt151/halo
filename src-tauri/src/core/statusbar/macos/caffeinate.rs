//! 原生防休眠（IOKit `IOPMAssertionCreateWithName`）。
//!
//! 无需起外部 `caffeinate` 子进程，零常驻开销；Halo 退出时内核自动释放 assertion。

use std::ffi::c_void;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde::Serialize;

use super::cf;
use crate::lock_ext::LockExt;

type IOPMAssertionID = u32;
const K_IOPM_ASSERTION_LEVEL_ON: u32 = 255;

#[link(name = "IOKit", kind = "framework")]
extern "C" {
    fn IOPMAssertionCreateWithName(
        assertion_type: *const c_void,
        assertion_level: u32,
        assertion_name: *const c_void,
        assertion_id: *mut IOPMAssertionID,
    ) -> i32;
    fn IOPMAssertionRelease(assertion_id: IOPMAssertionID) -> i32;
}

#[derive(Debug, Clone, Serialize)]
pub struct KeepAwakeState {
    pub active: bool,
    /// 剩余秒数；`None` 表示一直开启（无限期）或未开启。
    pub remaining_secs: Option<u64>,
    /// 预设分钟数：0=关，30/60=定时，-1=一直。
    pub preset_minutes: i32,
}

struct ActiveAssertion {
    id: IOPMAssertionID,
    preset_minutes: i32,
    expires_at: Option<Instant>,
    generation: u64,
}

static STATE: OnceLock<Mutex<Option<ActiveAssertion>>> = OnceLock::new();
/// 全局单调代际：关闭后不清零，旧定时线程醒来不会误杀新开启的防休眠。
static GENERATION: AtomicU64 = AtomicU64::new(0);
/// 定时上限 24 小时，防异常入参让 Instant 加法溢出。
const MAX_MINUTES: i32 = 24 * 60;

fn guard() -> &'static Mutex<Option<ActiveAssertion>> {
    STATE.get_or_init(|| Mutex::new(None))
}

/// 读取当前防休眠状态（自动清理已到期的 assertion）。
pub fn state() -> KeepAwakeState {
    let mut slot = guard().lock_ok();
    if let Some(active) = slot.as_ref() {
        if let Some(exp) = active.expires_at {
            if Instant::now() >= exp {
                if let Some(expired) = slot.take() {
                    unsafe {
                        let _ = IOPMAssertionRelease(expired.id);
                    }
                }
            }
        }
    }
    match slot.as_ref() {
        Some(active) => KeepAwakeState {
            active: true,
            remaining_secs: active
                .expires_at
                .map(|exp| exp.saturating_duration_since(Instant::now()).as_secs()),
            preset_minutes: active.preset_minutes,
        },
        None => KeepAwakeState {
            active: false,
            remaining_secs: None,
            preset_minutes: 0,
        },
    }
}

/// 设置防休眠档位：`0` 关闭，`> 0` 持续指定分钟，`< 0` 一直保持唤醒。
pub fn set_minutes(minutes: i32) -> Result<KeepAwakeState, String> {
    let minutes = minutes.min(MAX_MINUTES);
    let mut slot = guard().lock_ok();
    let next_gen = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;

    if let Some(old) = slot.take() {
        unsafe {
            let _ = IOPMAssertionRelease(old.id);
        }
    }

    if minutes == 0 {
        tracing::info!("防休眠已关闭");
        return Ok(KeepAwakeState {
            active: false,
            remaining_secs: None,
            preset_minutes: 0,
        });
    }

    let assertion_id = create_assertion()?;
    let expires_at = if minutes > 0 {
        Some(Instant::now() + Duration::from_secs(minutes as u64 * 60))
    } else {
        None
    };

    *slot = Some(ActiveAssertion {
        id: assertion_id,
        preset_minutes: if minutes < 0 { -1 } else { minutes },
        expires_at,
        generation: next_gen,
    });
    drop(slot);

    if minutes > 0 {
        let dur = Duration::from_secs(minutes as u64 * 60);
        std::thread::Builder::new()
            .name("halo-keep-awake-timer".into())
            .spawn(move || {
                std::thread::sleep(dur);
                let mut slot = guard().lock_ok();
                if slot.as_ref().is_some_and(|a| a.generation == next_gen) {
                    if let Some(old) = slot.take() {
                        unsafe {
                            let _ = IOPMAssertionRelease(old.id);
                        }
                        tracing::info!("防休眠定时到期，已自动释放");
                    }
                }
            })
            .ok();
    }

    tracing::info!(minutes, "防休眠已开启");
    Ok(state())
}

fn create_assertion() -> Result<IOPMAssertionID, String> {
    unsafe {
        let Some(kind) = cf::cfstr("PreventUserIdleDisplaySleep") else {
            return Err("无法创建 CFString".to_string());
        };
        let Some(name) = cf::cfstr("Halo Keep Awake") else {
            cf::release(kind);
            return Err("无法创建 CFString".to_string());
        };
        let mut id: IOPMAssertionID = 0;
        let ret = IOPMAssertionCreateWithName(kind, K_IOPM_ASSERTION_LEVEL_ON, name, &mut id);
        cf::release(name);
        cf::release(kind);
        if ret != 0 {
            return Err(format!("IOPMAssertionCreateWithName 返回错误码 {ret}"));
        }
        Ok(id)
    }
}
