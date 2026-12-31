use super::*;
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::mpsc::{channel, Sender};
use std::sync::Mutex;
use std::time::Duration;

extern "C" {
    fn sidecar_action(
        window: *mut c_void,
        op: i32,
        a: i32,
        b: i32,
        sink: extern "C" fn(*const c_char),
    );
    fn sidecar_fill(
        expected: *const c_char,
        text: *const c_char,
        sink: extern "C" fn(*const c_char),
    );
    fn sidecar_send(
        expected: *const c_char,
        text: *const c_char,
        sink: extern "C" fn(*const c_char),
    );
    fn sidecar_auto_send(
        expected: *const c_char,
        text: *const c_char,
        sink: extern "C" fn(*const c_char),
    );
}
extern "C" fn sink(ptr: *const c_char) {
    if !ptr.is_null() {
        // Swift owns the C string for the duration of this synchronous callback.
        if let Ok(data) = serde_json::from_slice(unsafe { CStr::from_ptr(ptr) }.to_bytes()) {
            crate::publish(data);
        }
    }
}
static FILL_TX: Mutex<Option<Sender<String>>> = Mutex::new(None);
static SEND_TX: Mutex<Option<Sender<String>>> = Mutex::new(None);
static AUTO_SEND_TX: Mutex<Option<Sender<String>>> = Mutex::new(None);
fn deliver(tx_slot: &Mutex<Option<Sender<String>>>, ptr: *const c_char) {
    if ptr.is_null() {
        return;
    }
    let text = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    if let Ok(mut guard) = tx_slot.lock() {
        if let Some(tx) = guard.take() {
            let _ = tx.send(text);
        }
    }
}
extern "C" fn fill_sink(ptr: *const c_char) {
    deliver(&FILL_TX, ptr);
}
extern "C" fn send_sink(ptr: *const c_char) {
    deliver(&SEND_TX, ptr);
}
extern "C" fn auto_send_sink(ptr: *const c_char) {
    deliver(&AUTO_SEND_TX, ptr);
}
impl WindowReader for Desktop {
    fn control(window: WebviewWindow, op: i32, a: i32, b: i32) -> Result<(), String> {
        let w = window.clone();
        window
            .run_on_main_thread(move || {
                if let Ok(p) = w.ns_window() {
                    unsafe { sidecar_action(p, op, a, b, sink) }
                }
            })
            .map_err(|e| e.to_string())
    }
    fn fill(app: &AppHandle, expected: &str, text: &str) -> Result<FillOutcome, String> {
        let expected_c = CString::new(expected).map_err(|_| "客户名称无效".to_string())?;
        let text_c = CString::new(text).map_err(|_| "回复内容包含无效字符".to_string())?;
        let (tx, rx) = channel::<String>();
        if let Ok(mut guard) = FILL_TX.lock() {
            *guard = Some(tx);
        }
        app.run_on_main_thread(move || unsafe {
            sidecar_fill(expected_c.as_ptr(), text_c.as_ptr(), fill_sink)
        })
        .map_err(|e| e.to_string())?;
        let raw = rx
            .recv_timeout(Duration::from_secs(30))
            .map_err(|_| "填入超时，请手动粘贴（已复制）。".to_string())?;
        serde_json::from_str::<FillOutcome>(&raw).map_err(|_| "填入结果无法解析，请手动粘贴。".into())
    }
    fn send(app: &AppHandle, expected: &str, text: &str) -> Result<FillOutcome, String> {
        let expected_c = CString::new(expected).map_err(|_| "客户名称无效".to_string())?;
        let text_c = CString::new(text).map_err(|_| "回复内容包含无效字符".to_string())?;
        let (tx, rx) = channel::<String>();
        if let Ok(mut guard) = SEND_TX.lock() {
            *guard = Some(tx);
        }
        app.run_on_main_thread(move || unsafe {
            sidecar_send(expected_c.as_ptr(), text_c.as_ptr(), send_sink)
        })
        .map_err(|e| e.to_string())?;
        let raw = rx
            .recv_timeout(Duration::from_secs(15))
            .map_err(|_| "发送结果未知，请立即核对微信。".to_string())?;
        serde_json::from_str::<FillOutcome>(&raw).map_err(|_| "发送结果无法解析，请立即核对微信。".into())
    }
    fn auto_send(app: &AppHandle, expected: &str, text: &str) -> Result<FillOutcome, String> {
        let expected_c = CString::new(expected).map_err(|_| "客户名称无效".to_string())?;
        let text_c = CString::new(text).map_err(|_| "回复内容包含无效字符".to_string())?;
        let (tx, rx) = channel::<String>();
        if let Ok(mut guard) = AUTO_SEND_TX.lock() {
            *guard = Some(tx);
        }
        app.run_on_main_thread(move || unsafe {
            sidecar_auto_send(expected_c.as_ptr(), text_c.as_ptr(), auto_send_sink)
        })
        .map_err(|e| e.to_string())?;
        let raw = rx
            .recv_timeout(Duration::from_secs(45))
            .map_err(|_| "自动发送超时，结果未知，请立即核对微信；不会重试。".to_string())?;
        serde_json::from_str::<FillOutcome>(&raw)
            .map_err(|_| "自动发送结果无法解析，请立即核对微信；不会重试。".into())
    }
}
