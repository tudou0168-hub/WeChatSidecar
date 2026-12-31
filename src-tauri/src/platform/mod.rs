use serde::{Deserialize, Serialize};
use tauri::{AppHandle, WebviewWindow};

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct FillOutcome {
    pub status: String,
    #[serde(default)]
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<String>,
}

pub trait WindowReader {
    fn control(window: WebviewWindow, op: i32, a: i32, b: i32) -> Result<(), String>;
    fn fill(_app: &AppHandle, _expected_customer: &str, _text: &str) -> Result<FillOutcome, String> {
        Ok(FillOutcome {
            status: "unsupported".into(),
            message: "当前系统不支持安全填入，请手动粘贴（已复制）。".into(),
            diagnostic: None,
        })
    }
    fn send(_app: &AppHandle, _expected_customer: &str, _text: &str) -> Result<FillOutcome, String> {
        Ok(FillOutcome {
            status: "unsupported".into(),
            message: "当前系统不支持确认发送，内容仍保留在输入框。".into(),
            diagnostic: None,
        })
    }
    fn auto_send(_app: &AppHandle, _expected_customer: &str, _text: &str) -> Result<FillOutcome, String> {
        Ok(FillOutcome {
            status: "unsupported".into(),
            message: "当前系统不支持自动发送，请手动处理。".into(),
            diagnostic: None,
        })
    }
}
pub struct Desktop;
#[cfg(target_os = "macos")]
mod mac;
#[cfg(target_os = "windows")]
mod windows;
#[cfg(not(any(target_os = "macos", target_os = "windows")))]
impl WindowReader for Desktop {
    fn control(_: WebviewWindow, _: i32, _: i32, _: i32) -> Result<(), String> {
        Err("当前系统暂未适配".into())
    }
}
