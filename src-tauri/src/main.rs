#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
mod automation;
mod llm;
mod memory;
mod platform;
mod sqlite;
mod store;

use llm::{Analysis, ChatMessage};
use platform::{Desktop, FillOutcome, WindowReader};
use serde::{Deserialize, Serialize};
use std::sync::Mutex;
use tauri::{Manager, WebviewWindow};

#[derive(Deserialize, Serialize, Clone)]
pub struct Message {
    pub side: String,
    pub text: String,
    pub score: f32,
}
#[derive(Deserialize, Serialize, Clone)]
pub struct Readout {
    pub title: String,
    pub confidence: f32,
    pub inset: u32,
    pub messages: Vec<Message>,
}
#[derive(Deserialize, Serialize, Clone)]
pub struct Snapshot {
    pub status: String,
    pub source: String,
    pub window: u32,
    pub revision: u64,
    pub dock: String,
    pub result: Option<Readout>,
}
pub(crate) fn current_snapshot() -> Option<Snapshot> {
    CURRENT.lock().ok().and_then(|s| s.clone())
}
static CURRENT: Mutex<Option<Snapshot>> = Mutex::new(None);
fn publish(mut new: Snapshot) {
    if let Ok(mut old) = CURRENT.lock() {
        if old.as_ref().is_some_and(|v| v.revision >= new.revision) {
            return;
        }
        if new.status != "reading"
            || new
                .result
                .as_ref()
                .is_some_and(|r| r.title.trim().is_empty())
        {
            new.result = None;
        }
        *old = Some(new)
    }
}
#[tauri::command]
fn latest(after: u64) -> Option<Snapshot> {
    CURRENT
        .lock()
        .ok()?
        .as_ref()
        .filter(|v| v.revision > after)
        .cloned()
}
#[tauri::command]
fn control(window: WebviewWindow, op: i32, a: i32, b: i32) -> Result<(), String> {
    if !(0..=8).contains(&op)
        || (op == 3 && !(0..3).contains(&a))
        || (op == 5 && (!(-1..=620).contains(&a) || !(50..=440).contains(&b)))
    {
        return Err("无效的窗口选项".into());
    }
    Desktop::control(window, op, a, b)
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
struct SettingsEdit {
    endpoint: String,
    model: String,
    enabled: bool,
    #[serde(default)]
    style_learning: bool,
    #[serde(default)]
    hermes_enabled: bool,
    #[serde(default)]
    hermes_skill: Option<String>,
    #[serde(default)]
    auto_generate: bool,
    #[serde(default)]
    api_key: Option<String>,
    #[serde(default)]
    clear_key: bool,
}
impl SettingsEdit {
    fn settings(&self) -> store::Settings {
        store::Settings {
            endpoint: self.endpoint.trim().to_string(),
            model: self.model.trim().to_string(),
            enabled: self.enabled,
            style_learning: self.style_learning,
            hermes_enabled: self.hermes_enabled,
            hermes_skill: self
                .hermes_skill
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("wechat-sales-reply")
                .to_string(),
            auto_generate: self.auto_generate,
        }
    }
}

pub(crate) fn is_local_endpoint(endpoint: &str) -> bool {
    let rest = endpoint
        .trim()
        .strip_prefix("http://")
        .or_else(|| endpoint.trim().strip_prefix("https://"))
        .unwrap_or("");
    let authority = rest.split('/').next().unwrap_or("");
    let hostport = authority.rsplit('@').next().unwrap_or("");
    if let Some(v6) = hostport.strip_prefix('[') {
        return v6.split(']').next().unwrap_or("") == "::1";
    }
    let host = hostport.split(':').next().unwrap_or("");
    matches!(host, "127.0.0.1" | "localhost" | "::1")
}

fn draft_key(edit: &SettingsEdit) -> Result<String, String> {
    if let Some(k) = edit.api_key.as_ref().map(|s| s.trim()).filter(|s| !s.is_empty()) {
        return Ok(k.to_string());
    }
    Ok(store::keychain_get().unwrap_or_default())
}

#[tauri::command]
fn get_settings() -> store::SettingsView {
    store::settings_with_key(&store::load_settings())
}

#[tauri::command]
fn save_settings(edit: SettingsEdit) -> Result<store::SettingsView, String> {
    let s = edit.settings();
    s.validate()?;
    if edit.clear_key && !edit.api_key.as_deref().is_some_and(|k| !k.trim().is_empty()) {
        store::keychain_delete()?;
    }
    if let Some(k) = edit.api_key.as_deref().map(str::trim).filter(|k| !k.is_empty()) {
        store::keychain_set(k)?;
    }
    store::save_settings(&s)?;
    Ok(store::settings_with_key(&s))
}

#[tauri::command]
fn test_model(edit: SettingsEdit) -> Result<String, String> {
    let s = edit.settings();
    s.validate()?;
    if s.hermes_enabled {
        return llm::test_hermes(&s.hermes_skill);
    }
    let key = draft_key(&edit)?;
    if key.is_empty() && !is_local_endpoint(&s.endpoint) {
        return Err("请先填写 API Key（本机地址可留空）".into());
    }
    llm::test_connection(&s, &key)
}

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
struct AnalyzeRequest {
    customer: String,
    messages: Vec<ChatMessage>,
    #[serde(default)]
    instruction: String,
}
#[derive(Serialize, Clone, Debug)]
struct ChatReply {
    analysis: Analysis,
    memory_used: usize,
}

pub(crate) fn memory_db() -> Result<sqlite::Db, String> {
    let dir = store::data_dir();
    std::fs::create_dir_all(&dir).map_err(|e| format!("无法创建数据目录：{e}"))?;
    memory::init(&dir.join("memory.db").to_string_lossy())
}

#[tauri::command]
fn analyze_chat(req: AnalyzeRequest) -> Result<ChatReply, String> {
    let settings = store::load_settings();
    if !settings.enabled {
        return Err("尚未启用模型分析：请在模型设置中填写地址、模型并勾选启用。".into());
    }
    settings.validate()?;
    let key = if settings.hermes_enabled {
        String::new()
    } else {
        let key = store::keychain_get().unwrap_or_default();
        if key.is_empty() && !is_local_endpoint(&settings.endpoint) {
            return Err("尚未配置 API Key：请在模型设置中保存密钥（仅存入系统钥匙串）。".into());
        }
        key
    };
    let customer = req.customer.trim();
    if customer.is_empty() || customer.chars().count() > 60 {
        return Err("当前客户标题不可用，无法分析。".into());
    }
    let messages: Vec<ChatMessage> = req
        .messages
        .into_iter()
        .filter(|m| !m.text.trim().is_empty())
        .take(40)
        .collect();
    if messages.is_empty() {
        return Err("当前没有可分析的对话文字。".into());
    }
    if req.instruction.chars().count() > 300 {
        return Err("补充要求请控制在 300 字以内。".into());
    }
    let mut memory_lines: Vec<String> = Vec::new();
    let mut style: Vec<String> = Vec::new();
    if let Ok(db) = memory_db() {
        if let Ok(facts) = memory::facts_for(&db, customer) {
            for f in facts {
                memory_lines.push(format!("事实：{}", f.text));
            }
        }
        if let Ok(promises) = memory::open_promises(&db, Some(customer)) {
            for p in promises {
                memory_lines.push(format!("未兑现承诺：{}", p.text));
            }
        }
        if settings.style_learning {
            if let Ok(samples) = memory::style_samples(&db) {
                style = samples;
            }
        }
    }
    let memory_used = memory_lines.len();
    let analysis = if settings.hermes_enabled {
        llm::analyze_hermes(
            &settings,
            customer,
            &messages,
            &req.instruction,
            &memory_lines,
            &style,
        )?
    } else {
        llm::analyze(
            &settings,
            &key,
            customer,
            &messages,
            &req.instruction,
            &memory_lines,
            &style,
        )?
    };
    Ok(ChatReply {
        analysis,
        memory_used,
    })
}

#[tauri::command]
fn memory_list_customers() -> Result<Vec<String>, String> {
    let db = memory_db()?;
    memory::customers(&db)
}
#[tauri::command]
fn memory_import(format: String, text: String) -> Result<memory::ImportResult, String> {
    let db = memory_db()?;
    memory::import_into(&db, &format.to_ascii_lowercase(), &text)
}
#[tauri::command]
fn memory_search(query: String, customer: Option<String>) -> Result<Vec<memory::MemoryItem>, String> {
    let db = memory_db()?;
    memory::search(&db, &query, customer.as_deref())
}
#[tauri::command]
fn memory_open_promises(customer: Option<String>) -> Result<Vec<memory::MemoryItem>, String> {
    let db = memory_db()?;
    memory::open_promises(&db, customer.as_deref())
}
#[tauri::command]
fn memory_add_note(
    customer: String,
    kind: String,
    text: String,
    status: String,
) -> Result<bool, String> {
    let db = memory_db()?;
    memory::add_note(&db, &customer, &kind, &text, &status)
}
#[tauri::command]
fn memory_style_save(text: String) -> Result<(), String> {
    let db = memory_db()?;
    memory::remember_style(&db, &text)
}
#[tauri::command]
fn memory_style_list() -> Result<Vec<String>, String> {
    let db = memory_db()?;
    memory::style_samples(&db)
}

fn check_fill_target(snapshot: Option<&Snapshot>, expected_customer: &str) -> Result<(), String> {
    let expected = expected_customer.trim();
    if expected.is_empty() {
        return Err("当前客户未知，已保留复制，请手动粘贴。".into());
    }
    let Some(s) = snapshot else {
        return Err("当前没有已确认的会话，已保留复制，请手动粘贴。".into());
    };
    let Some(r) = s.result.as_ref() else {
        return Err("会话正在切换或身份未确认，已保留复制，请手动粘贴。".into());
    };
    if s.status != "reading" || r.confidence < 0.55 || r.title.trim().is_empty() {
        return Err("当前会话身份不确定，已保留复制，请手动粘贴。".into());
    }
    if r.title.trim() != expected {
        return Err("客户已切换，旧回复不会填入；已保留复制。".into());
    }
    Ok(())
}

#[tauri::command]
async fn fill_reply(
    app: tauri::AppHandle,
    customer: String,
    text: String,
) -> Result<FillOutcome, String> {
    let text = text.trim().to_string();
    if text.is_empty() {
        return Err("回复内容为空".into());
    }
    if text.chars().count() > 1000 {
        return Err("回复过长，请缩短后再填入".into());
    }
    let snapshot = CURRENT.lock().ok().and_then(|s| s.clone());
    check_fill_target(snapshot.as_ref(), &customer)?;
    automation::note_manual(&customer, &text);
    // The Swift fill callback needs the main loop alive, so never block the main thread here.
    tauri::async_runtime::spawn_blocking(move || Desktop::fill(&app, &customer, &text))
        .await
        .map_err(|e| format!("填入任务失败，请手动粘贴（已复制）：{e}"))?
}

fn check_send_target(snapshot: Option<&Snapshot>, expected_customer: &str) -> Result<(), String> {
    check_fill_target(snapshot, expected_customer).map_err(|e| {
        e.replace("已保留复制，请手动粘贴", "不会发送，请核对微信")
            .replace("已保留复制", "不会发送")
    })
}

#[tauri::command]
async fn send_reply(
    app: tauri::AppHandle,
    customer: String,
    text: String,
) -> Result<FillOutcome, String> {
    let text = text.trim().to_string();
    if text.is_empty() {
        return Err("回复内容为空".into());
    }
    if text.chars().count() > 1000 {
        return Err("回复过长，请缩短后再发送".into());
    }
    let snapshot = CURRENT.lock().ok().and_then(|s| s.clone());
    check_send_target(snapshot.as_ref(), &customer)?;
    automation::note_manual(&customer, &text);
    tauri::async_runtime::spawn_blocking(move || Desktop::send(&app, &customer, &text))
        .await
        .map_err(|e| format!("发送任务失败，请立即核对微信：{e}"))?
}

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            latest,
            control,
            get_settings,
            save_settings,
            test_model,
            analyze_chat,
            memory_list_customers,
            memory_import,
            memory_search,
            memory_open_promises,
            memory_add_note,
            memory_style_save,
            memory_style_list,
            fill_reply,
            send_reply,
            automation::automation_state,
            automation::automation_set_master,
            automation::automation_bind_current,
            automation::automation_set_customer_auto,
            automation::automation_resume,
            automation::automation_cancel_pending,
            automation::automation_emergency_stop,
            automation::automation_clear_audit,
            automation::automation_export
        ])
        .setup(|app| {
            let w = app.get_webview_window("main").unwrap();
            w.center()?;
            w.show()?;
            if std::env::args().any(|v| v == "--sample") {
                Desktop::control(w, 2, 0, 0)?;
            }
            automation::spawn_worker(app.handle().clone());
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("启动窗口失败");
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reject_late_and_clear_on_switch() {
        let mut frame = Snapshot {
            revision: 1,
            window: 5,
            source: "sample".into(),
            status: "reading".into(),
            dock: "right".into(),
            result: Some(Readout {
                title: "A".into(),
                confidence: 1.,
                messages: vec![],
                inset: 0,
            }),
        };
        publish(frame.clone());
        assert!(latest(0).unwrap().result.is_some());
        let old = frame.clone();
        frame.revision = 2;
        frame.status = "scanning".into();
        publish(frame);
        publish(old);
        assert!(latest(1).unwrap().result.is_none());
        assert!(latest(2).is_none());
    }
    #[test]
    fn fill_guard_rejects_switched_or_uncertain_customer() {
        let snap = |title: &str, status: &str, conf: f32| Snapshot {
            revision: 1,
            window: 1,
            source: "live".into(),
            status: status.into(),
            dock: "right".into(),
            result: Some(Readout {
                title: title.into(),
                confidence: conf,
                messages: vec![],
                inset: 0,
            }),
        };
        assert!(check_fill_target(None, "A").is_err());
        let a = snap("A", "reading", 0.9);
        assert!(check_fill_target(Some(&a), "A").is_ok());
        assert!(check_fill_target(Some(&a), "B").is_err());
        assert!(check_fill_target(Some(&snap("B", "reading", 0.9)), "A").is_err());
        assert!(check_fill_target(Some(&snap("A", "scanning", 0.9)), "A").is_err());
        assert!(check_fill_target(Some(&snap("A", "reading", 0.4)), "A").is_err());
        assert!(check_send_target(Some(&snap("A", "reading", 0.9)), "A").is_ok());
        assert!(check_send_target(Some(&snap("A", "reading", 0.9)), "B").is_err());
        assert!(check_send_target(Some(&snap("A", "scanning", 0.9)), "A").is_err());
        assert!(check_send_target(None, "A").is_err());
    }
    #[test]
    fn local_endpoints_detected() {
        assert!(is_local_endpoint("http://127.0.0.1:1234/v1"));
        assert!(is_local_endpoint("http://localhost:8645/v1"));
        assert!(is_local_endpoint("http://[::1]:1234/v1"));
        assert!(!is_local_endpoint("https://api.openai.com/v1"));
        assert!(!is_local_endpoint("http://127.0.0.1.evil.com/v1"));
    }
}
