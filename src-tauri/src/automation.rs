use crate::llm::{Analysis, ChatMessage};
use crate::platform::{Desktop, WindowReader};
use crate::sqlite::Db;
use crate::store::{self, Settings};
use serde::Serialize;
use std::sync::mpsc::{channel, Receiver, TryRecvError};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::AppHandle;

pub const DEBOUNCE: Duration = Duration::from_secs(2);
pub const CANCEL_WINDOW: Duration = Duration::from_secs(5);
const GENERATE_TIMEOUT: Duration = Duration::from_secs(130);

const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS auto_config (
  id INTEGER PRIMARY KEY CHECK(id=1),
  enabled INTEGER NOT NULL DEFAULT 0
);
INSERT OR IGNORE INTO auto_config(id, enabled) VALUES(1, 0);
CREATE TABLE IF NOT EXISTS bindings (
  title TEXT PRIMARY KEY,
  customer TEXT NOT NULL,
  auto INTEGER NOT NULL DEFAULT 0,
  paused INTEGER NOT NULL DEFAULT 0,
  pause_reason TEXT NOT NULL DEFAULT '',
  draft TEXT NOT NULL DEFAULT '',
  handled_fp TEXT NOT NULL DEFAULT '',
  last_sent TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS audit (
  id INTEGER PRIMARY KEY,
  ts TEXT NOT NULL DEFAULT (datetime('now')),
  customer TEXT NOT NULL,
  text TEXT NOT NULL DEFAULT '',
  kind TEXT NOT NULL,
  model TEXT NOT NULL DEFAULT '',
  result TEXT NOT NULL,
  detail TEXT NOT NULL DEFAULT ''
);
"#;

pub fn init(path: &str) -> Result<Db, String> {
    let db = Db::open(path)?;
    db.exec(SCHEMA)?;
    // Migration for databases created before last_sent was added.
    let _ = db.exec("ALTER TABLE bindings ADD COLUMN last_sent TEXT NOT NULL DEFAULT ''");
    Ok(db)
}

fn open_db() -> Result<Db, String> {
    let dir = store::data_dir();
    std::fs::create_dir_all(&dir).map_err(|e| format!("无法创建数据目录：{e}"))?;
    init(&dir.join("automation.db").to_string_lossy())
}

#[derive(Clone, Debug)]
struct Binding {
    title: String,
    customer: String,
    auto: bool,
    paused: bool,
    pause_reason: String,
    draft: String,
    handled_fp: String,
    last_sent: String,
}
#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct BindingView {
    pub title: String,
    pub customer: String,
    pub auto: bool,
    pub paused: bool,
    pub pause_reason: String,
    pub draft: String,
}
impl From<Binding> for BindingView {
    fn from(b: Binding) -> Self {
        Self {
            title: b.title,
            customer: b.customer,
            auto: b.auto,
            paused: b.paused,
            pause_reason: b.pause_reason,
            draft: b.draft,
        }
    }
}
#[derive(Serialize, Clone, Debug)]
pub struct AuditView {
    pub id: i64,
    pub ts: String,
    pub customer: String,
    pub text: String,
    pub kind: String,
    pub model: String,
    pub result: String,
    pub detail: String,
}
#[derive(Serialize, Clone, Debug)]
pub struct PendingView {
    pub title: String,
    pub customer: String,
    pub text: String,
    pub model: String,
    pub remaining_ms: u64,
}
#[derive(Serialize, Clone, Debug)]
pub struct CurrentAutoView {
    pub title: String,
    pub customer: String,
    pub bound: bool,
    pub auto: bool,
    pub paused: bool,
    pub pause_reason: String,
    pub draft: String,
}
#[derive(Serialize, Clone, Debug)]
pub struct AutoState {
    pub enabled: bool,
    pub model_enabled: bool,
    pub current: Option<CurrentAutoView>,
    pub bindings: Vec<BindingView>,
    pub audit: Vec<AuditView>,
    pub pending: Option<PendingView>,
    pub generating: Option<String>,
    pub phase: String,
    pub detail: String,
}

fn bool_of(s: &str) -> bool {
    s == "1" || s.eq_ignore_ascii_case("true")
}
fn bstr(v: bool) -> &'static str {
    if v {
        "1"
    } else {
        "0"
    }
}

fn audit_from_row(r: Vec<String>) -> AuditView {
    AuditView {
        id: r.first().and_then(|s| s.parse().ok()).unwrap_or(0),
        ts: r.get(1).cloned().unwrap_or_default(),
        customer: r.get(2).cloned().unwrap_or_default(),
        text: r.get(3).cloned().unwrap_or_default(),
        kind: r.get(4).cloned().unwrap_or_default(),
        model: r.get(5).cloned().unwrap_or_default(),
        result: r.get(6).cloned().unwrap_or_default(),
        detail: r.get(7).cloned().unwrap_or_default(),
    }
}
fn binding_from_row(r: Vec<String>) -> Option<Binding> {
    if r.len() < 8 {
        return None;
    }
    Some(Binding {
        title: r[0].clone(),
        customer: r[1].clone(),
        auto: bool_of(&r[2]),
        paused: bool_of(&r[3]),
        pause_reason: r[4].clone(),
        draft: r[5].clone(),
        handled_fp: r[6].clone(),
        last_sent: r[7].clone(),
    })
}

fn get_master(db: &Db) -> bool {
    db.query("SELECT enabled FROM auto_config WHERE id=1", &[])
        .ok()
        .and_then(|r| r.first().and_then(|v| v.first()).cloned())
        .map(|v| bool_of(&v))
        .unwrap_or(false)
}
fn set_master(db: &Db, on: bool) -> Result<(), String> {
    db.run(
        "INSERT INTO auto_config(id, enabled) VALUES(1, ?) ON CONFLICT(id) DO UPDATE SET enabled=excluded.enabled",
        &[bstr(on)],
    )?;
    Ok(())
}
fn get_binding(db: &Db, title: &str) -> Option<Binding> {
    db.query(
        "SELECT title, customer, auto, paused, pause_reason, draft, handled_fp, last_sent FROM bindings WHERE title=?",
        &[title],
    )
    .ok()
    .and_then(|rows| rows.into_iter().next())
    .and_then(binding_from_row)
}
fn list_bindings(db: &Db) -> Vec<BindingView> {
    db.query(
        "SELECT title, customer, auto, paused, pause_reason, draft, handled_fp, last_sent FROM bindings ORDER BY customer",
        &[],
    )
    .map(|rows| {
        rows.into_iter()
            .filter_map(binding_from_row)
            .map(BindingView::from)
            .collect()
    })
    .unwrap_or_default()
}
fn bind_customer(db: &Db, title: &str, alias: &str) -> Result<(), String> {
    let old = get_binding(db, title);
    if let Some(old) = old {
        if old.customer == alias {
            db.run(
                "UPDATE bindings SET updated_at=datetime('now') WHERE title=?",
                &[title],
            )?;
        } else {
            // A different alias is a different confirmed identity: start dormant.
            db.run(
                "UPDATE bindings SET customer=?, auto=0, paused=0, pause_reason='', draft='', handled_fp='', last_sent='', updated_at=datetime('now') WHERE title=?",
                &[alias, title],
            )?;
        }
    } else {
        db.run(
            "INSERT INTO bindings(title, customer, auto, paused, pause_reason, draft, handled_fp) VALUES(?, ?, 0, 0, '', '', '')",
            &[title, alias],
        )?;
    }
    Ok(())
}
fn set_auto(db: &Db, title: &str, on: bool) -> Result<(), String> {
    if get_binding(db, title).is_none() {
        return Err("当前会话尚未绑定客户，不能开启自动模式".into());
    }
    db.run(
        "UPDATE bindings SET auto=?, updated_at=datetime('now') WHERE title=?",
        &[bstr(on), title],
    )?;
    Ok(())
}
fn set_handled(db: &Db, title: &str, fp: &str) {
    let _ = db.run(
        "UPDATE bindings SET handled_fp=? WHERE title=?",
        &[fp, title],
    );
}
fn clear_last_sent(db: &Db, title: &str) {
    let _ = db.run("UPDATE bindings SET last_sent='' WHERE title=?", &[title]);
}
fn record_auto_sent(db: &Db, title: &str, fp: &str, text: &str) {
    let _ = db.run(
        "UPDATE bindings SET handled_fp=?, last_sent=? WHERE title=?",
        &[fp, text, title],
    );
}
fn pause_binding(db: &Db, title: &str, reason: &str, draft: &str, fp: &str) {
    let reason: String = reason.chars().take(240).collect();
    let _ = db.run(
        "UPDATE bindings SET paused=1, pause_reason=?, draft=?, handled_fp=?, updated_at=datetime('now') WHERE title=?",
        &[&reason, draft, fp, title],
    );
}
fn resume_binding(db: &Db, title: &str) -> Result<(), String> {
    if get_binding(db, title).is_none() {
        return Err("尚未绑定该客户".into());
    }
    db.run(
        "UPDATE bindings SET auto=1, paused=0, pause_reason='', draft='', updated_at=datetime('now') WHERE title=?",
        &[title],
    )?;
    Ok(())
}
fn add_audit(
    db: &Db,
    customer: &str,
    text: &str,
    kind: &str,
    model: &str,
    result: &str,
    detail: &str,
) -> Result<(), String> {
    let text: String = text.chars().take(1000).collect();
    let detail: String = detail.chars().take(400).collect();
    db.run(
        "INSERT INTO audit(customer, text, kind, model, result, detail) VALUES(?,?,?,?,?,?)",
        &[customer, &text, kind, model, result, &detail],
    )?;
    Ok(())
}
fn list_audit(db: &Db, limit: usize) -> Vec<AuditView> {
    db.query(
        &format!("SELECT id, ts, customer, text, kind, model, result, detail FROM audit ORDER BY id DESC LIMIT {limit}"),
        &[],
    )
    .map(|rows| rows.into_iter().map(audit_from_row).collect())
    .unwrap_or_default()
}
fn all_audit(db: &Db) -> Vec<AuditView> {
    db.query(
        "SELECT id, ts, customer, text, kind, model, result, detail FROM audit ORDER BY id ASC",
        &[],
    )
    .map(|rows| rows.into_iter().map(audit_from_row).collect())
    .unwrap_or_default()
}
fn clear_audit(db: &Db) -> Result<(), String> {
    db.exec("DELETE FROM audit")?;
    Ok(())
}

fn csv_field(s: &str) -> String {
    if s.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", s.replace('"', "\"\""))
    } else {
        s.to_string()
    }
}
pub fn format_audit(rows: &[AuditView], format: &str) -> Result<String, String> {
    match format {
        "json" => serde_json::to_string_pretty(rows).map_err(|e| e.to_string()),
        "csv" => {
            let mut out = String::from("时间,客户,内容,类型,模型,结果,说明\n");
            for r in rows {
                out.push_str(&[
                    csv_field(&r.ts),
                    csv_field(&r.customer),
                    csv_field(&r.text),
                    csv_field(&r.kind),
                    csv_field(&r.model),
                    csv_field(&r.result),
                    csv_field(&r.detail),
                ]
                .join(","));
                out.push('\n');
            }
            Ok(out)
        }
        _ => Err("导出格式仅支持 JSON 或 CSV".into()),
    }
}

pub const HIGH_RISK_CUES: &[&str] = &[
    "报价", "价格", "多少钱", "价钱", "费用", "优惠", "折扣", "打折", "库存", "现货", "交期",
    "发货", "到货", "多久到", "运费", "合同", "付款", "支付", "定金", "尾款", "退款", "退货",
    "投诉", "纠纷", "举报", "法律", "律师", "起诉", "医疗", "诊断", "用药", "金融", "贷款",
    "理财", "保险", "隐私", "身份证", "银行卡", "密码", "验证码", "账号安全",
];

fn risk_is_empty(risk: &str) -> bool {
    let t = risk.trim().trim_matches(|c: char| "。；;，,、 ".contains(c));
    t.is_empty()
        || matches!(
            t.to_ascii_lowercase().as_str(),
            "无" | "暂无" | "没有" | "none" | "无风险" | "暂无风险" | "未发现" | "未发现风险"
                | "无特别风险" | "不涉及" | "n/a" | "na" | "nil"
        )
}

#[derive(Debug, PartialEq)]
pub enum AutoDecision {
    Send(String),
    Pause {
        code: &'static str,
        reason: String,
        draft: String,
    },
}

fn reply_risky(reply: &str) -> Option<&'static str> {
    const PROMISE: &[&str] = &[
        "报价", "价格", "多少钱", "优惠", "折扣", "库存", "现货", "交期", "发货", "到货",
        "运费", "保证", "承诺", "一定", "肯定", "包退", "退款", "赔偿", "合同", "定金",
        "尾款", "发票", "http://", "https://", "www.",
    ];
    if let Some(cue) = PROMISE.iter().find(|c| reply.contains(**c)) {
        return Some(cue);
    }
    // Never let an auto reply contain concrete money/percent/date-like promises.
    let chars: Vec<char> = reply.chars().collect();
    for (i, c) in chars.iter().enumerate() {
        if matches!(c, '¥' | '￥' | '%' | '元' | '折') {
            return Some("金额/比例");
        }
        if c.is_ascii_digit() {
            let after = chars.get(i + 1).copied().unwrap_or(' ');
            if matches!(after, '天' | '周' | '月' | '年' | '台' | '件' | '套' | '元' | '%') {
                return Some("具体数字承诺");
            }
        }
    }
    None
}

/// Deterministic pre-send policy. Any risk, promise or malformed reply pauses
/// auto sending and keeps the recommended draft for human takeover.
pub fn decide_auto(messages: &[ChatMessage], analysis: &Analysis) -> AutoDecision {
    let draft = analysis.replies.recommend.text.trim().to_string();
    let peers: Vec<&str> = messages
        .iter()
        .filter(|m| m.side == "peer")
        .rev()
        .take(3)
        .map(|m| m.text.as_str())
        .collect();
    if let Some(cue) = peers
        .iter()
        .flat_map(|p| HIGH_RISK_CUES.iter().map(move |c| (p, c)))
        .find(|(p, c)| p.contains(**c))
    {
        return AutoDecision::Pause {
            code: "high_risk",
            reason: format!("高风险话题「{}」，需人工确认后再发送", cue.1),
            draft,
        };
    }
    if !risk_is_empty(&analysis.risk) {
        return AutoDecision::Pause {
            code: "high_risk",
            reason: format!("模型提示需核实：{}", analysis.risk.trim()),
            draft,
        };
    }
    if draft.is_empty() {
        return AutoDecision::Pause {
            code: "invalid_reply",
            reason: "模型没有给出可发送的推荐回复".into(),
            draft,
        };
    }
    if draft.chars().count() > 300 {
        return AutoDecision::Pause {
            code: "invalid_reply",
            reason: "推荐回复过长（超过 300 字），请人工删改".into(),
            draft,
        };
    }
    if draft.matches(['?', '？']).count() > 1 {
        return AutoDecision::Pause {
            code: "invalid_reply",
            reason: "推荐回复包含多个问题，请人工确认".into(),
            draft,
        };
    }
    if let Some(cue) = reply_risky(&draft) {
        return AutoDecision::Pause {
            code: "invalid_reply",
            reason: format!("推荐回复包含具体承诺或数字（{}），请人工确认", cue),
            draft,
        };
    }
    AutoDecision::Send(draft)
}

pub fn conversation_fp(messages: &[ChatMessage]) -> String {
    let mut h: u32 = 2166136261;
    for m in messages {
        let line = format!("{}\u{1}{}\u{2}", m.side, m.text.trim());
        for b in line.as_bytes() {
            h ^= *b as u32;
            h = h.wrapping_mul(16777619);
        }
    }
    format!("{}:{:x}", messages.len(), h)
}

#[derive(Clone)]
struct LiveView {
    title: String,
    messages: Vec<ChatMessage>,
    fp: String,
    last_side: String,
    last_text: String,
}
fn live_view(snap: &Option<crate::Snapshot>) -> Option<LiveView> {
    let s = snap.as_ref()?;
    if s.source != "live" || s.status != "reading" {
        return None;
    }
    let r = s.result.as_ref()?;
    let title = r.title.trim().to_string();
    if title.is_empty() || r.confidence < 0.55 {
        return None;
    }
    let messages: Vec<ChatMessage> = r
        .messages
        .iter()
        .filter(|m| !m.text.trim().is_empty())
        .take(40)
        .map(|m| ChatMessage {
            side: m.side.clone(),
            text: m.text.trim().to_string(),
        })
        .collect();
    let last_side = messages.last().map(|m| m.side.clone()).unwrap_or_default();
    let last_text = messages.last().map(|m| m.text.trim().to_string()).unwrap_or_default();
    let fp = conversation_fp(&messages);
    Some(LiveView {
        title,
        messages,
        fp,
        last_side,
        last_text,
    })
}

struct RuntimePending {
    title: String,
    customer: String,
    fp: String,
    text: String,
    model: String,
    send_at: Instant,
}
#[derive(Default)]
struct Runtime {
    pending: Option<RuntimePending>,
    cancel_requested: bool,
    generating_for: Option<String>,
    phase: String,
    detail: String,
}
static RUNTIME: Mutex<Option<Runtime>> = Mutex::new(None);
fn with_runtime<T>(f: impl FnOnce(&mut Runtime) -> T) -> T {
    let mut guard = RUNTIME.lock().unwrap_or_else(|e| e.into_inner());
    let rt = guard.get_or_insert_with(Runtime::default);
    f(rt)
}

pub fn state() -> Result<AutoState, String> {
    let db = open_db()?;
    let settings = store::load_settings();
    let master = get_master(&db);
    let snap = crate::current_snapshot();
    let live = live_view(&snap);
    let current = live.as_ref().map(|l| {
        if let Some(b) = get_binding(&db, &l.title) {
            CurrentAutoView {
                title: l.title.clone(),
                customer: b.customer.clone(),
                bound: true,
                auto: b.auto,
                paused: b.paused,
                pause_reason: b.pause_reason,
                draft: b.draft,
            }
        } else {
            CurrentAutoView {
                title: l.title.clone(),
                customer: l.title.clone(),
                bound: false,
                auto: false,
                paused: false,
                pause_reason: String::new(),
                draft: String::new(),
            }
        }
    });
    let (pending, generating, rt_phase, rt_detail) = with_runtime(|rt| {
        (
            rt.pending.as_ref().map(|p| {
                let left = p
                    .send_at
                    .saturating_duration_since(Instant::now())
                    .as_millis() as u64;
                PendingView {
                    title: p.title.clone(),
                    customer: p.customer.clone(),
                    text: p.text.clone(),
                    model: p.model.clone(),
                    remaining_ms: left,
                }
            }),
            rt.generating_for.clone(),
            rt.phase.clone(),
            rt.detail.clone(),
        )
    });
    let (phase, detail) = if !settings.enabled {
        ("model_disabled".to_string(), "模型未启用，自动模式不会生成或发送。".into())
    } else if !master {
        ("off".to_string(), "自动模式总开关已关闭。".into())
    } else if live.is_none() {
        ("inactive".to_string(), "请把微信当前聊天切到前台并保持会话身份清晰。".into())
    } else if let Some(c) = current.as_ref() {
        if !c.bound {
            ("unbound".to_string(), "当前会话尚未绑定客户，不能自动发送。".into())
        } else if c.paused {
            ("paused".to_string(), c.pause_reason.clone())
        } else if !c.auto {
            ("customer_off".to_string(), "尚未为当前客户开启自动回复。".into())
        } else if pending.is_some() {
            ("countdown".to_string(), String::new())
        } else if generating.is_some() {
            ("generating".to_string(), rt_detail)
        } else if rt_phase.is_empty() || rt_phase == "stopped" {
            ("idle".to_string(), "等待客户新消息".into())
        } else {
            (rt_phase, rt_detail)
        }
    } else {
        ("idle".to_string(), rt_detail)
    };
    Ok(AutoState {
        enabled: master,
        model_enabled: settings.enabled,
        current,
        bindings: list_bindings(&db),
        audit: list_audit(&db, 30),
        pending,
        generating,
        phase,
        detail,
    })
}

#[tauri::command]
pub fn automation_state() -> Result<AutoState, String> {
    state()
}

#[tauri::command]
pub fn automation_set_master(enabled: bool) -> Result<(), String> {
    let db = open_db()?;
    set_master(&db, enabled)?;
    if !enabled {
        with_runtime(|rt| {
            rt.cancel_requested = true;
            rt.generating_for = None;
            rt.phase = "off".into();
            rt.detail = String::new();
        });
    } else {
        with_runtime(|rt| {
            rt.phase = "idle".into();
            rt.detail = "等待客户新消息".into();
        });
    }
    Ok(())
}

#[tauri::command]
pub fn automation_bind_current(alias: String) -> Result<(), String> {
    let alias = alias.trim();
    if alias.is_empty() || alias.chars().count() > 60 || alias.contains(['\n', '\r', '\t']) {
        return Err("客户备注需为 1–60 个字符，且不含换行或制表符".into());
    }
    let snap = crate::current_snapshot().ok_or("当前没有可确认的微信会话")?;
    if snap.source != "live" {
        return Err("模拟会话不能绑定自动模式，请切到真实微信窗口".into());
    }
    let live = live_view(&Some(snap)).ok_or("当前会话标题或识别结果不确定，无法绑定")?;
    let db = open_db()?;
    bind_customer(&db, &live.title, alias)?;
    // Only messages received after binding/enabling trigger automatic sending.
    set_handled(&db, &live.title, &live.fp);
    Ok(())
}

#[tauri::command]
pub fn automation_set_customer_auto(title: String, enabled: bool) -> Result<(), String> {
    let title = title.trim();
    let db = open_db()?;
    set_auto(&db, title, enabled)?;
    if enabled {
        if let Some(live) = live_view(&crate::current_snapshot()) {
            if live.title == title {
                set_handled(&db, title, &live.fp);
            }
        }
    } else {
        with_runtime(|rt| {
            if rt.pending.as_ref().is_some_and(|p| p.title == title) {
                rt.cancel_requested = true;
            }
        });
    }
    Ok(())
}

#[tauri::command]
pub fn automation_resume(title: String) -> Result<(), String> {
    let title = title.trim();
    let db = open_db()?;
    resume_binding(&db, title)?;
    Ok(())
}

#[tauri::command]
pub fn automation_cancel_pending() -> Result<(), String> {
    with_runtime(|rt| rt.cancel_requested = true);
    Ok(())
}

#[tauri::command]
pub fn automation_emergency_stop() -> Result<(), String> {
    let db = open_db()?;
    set_master(&db, false)?;
    with_runtime(|rt| {
        rt.cancel_requested = true;
        rt.generating_for = None;
        rt.phase = "off".into();
        rt.detail = String::new();
    });
    Ok(())
}

#[tauri::command]
pub fn automation_clear_audit() -> Result<(), String> {
    let db = open_db()?;
    clear_audit(&db)
}

#[tauri::command]
pub fn automation_export(format: String) -> Result<String, String> {
    let db = open_db()?;
    let rows = all_audit(&db);
    let text = format_audit(&rows, &format.to_ascii_lowercase())?;
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    let dir = std::path::PathBuf::from(home).join("Downloads");
    let dir = if dir.is_dir() {
        dir
    } else {
        store::data_dir()
    };
    std::fs::create_dir_all(&dir).map_err(|e| format!("无法创建导出目录：{e}"))?;
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let ext = if format.eq_ignore_ascii_case("csv") { "csv" } else { "json" };
    let path = dir.join(format!("会话助手自动发送记录-{nanos}.{ext}"));
    std::fs::write(&path, text).map_err(|e| format!("无法写入导出文件：{e}"))?;
    Ok(path.to_string_lossy().into_owned())
}

fn gather_context(customer: &str, settings: &Settings) -> (Vec<String>, Vec<String>) {
    let mut memory_lines = Vec::new();
    let mut style = Vec::new();
    if let Ok(db) = crate::memory_db() {
        if let Ok(facts) = crate::memory::facts_for(&db, customer) {
            for f in facts {
                memory_lines.push(format!("事实：{}", f.text));
            }
        }
        if let Ok(promises) = crate::memory::open_promises(&db, Some(customer)) {
            for p in promises {
                memory_lines.push(format!("未兑现承诺：{}", p.text));
            }
        }
        if settings.style_learning {
            if let Ok(samples) = crate::memory::style_samples(&db) {
                style = samples;
            }
        }
    }
    (memory_lines, style)
}

pub(crate) fn generate_reply(
    settings: &Settings,
    customer: &str,
    messages: &[ChatMessage],
) -> Result<(Analysis, String), String> {
    if !settings.enabled {
        return Err("尚未启用模型分析".into());
    }
    settings.validate()?;
    let model = if settings.hermes_enabled {
        format!("hermes:{}", settings.hermes_skill)
    } else {
        format!("cloud:{}", settings.model)
    };
    let key = if settings.hermes_enabled {
        String::new()
    } else {
        let key = store::keychain_get().unwrap_or_default();
        if key.is_empty() && !crate::is_local_endpoint(&settings.endpoint) {
            return Err("尚未配置 API Key".into());
        }
        key
    };
    let (memory_lines, style) = gather_context(customer, settings);
    let analysis = if settings.hermes_enabled {
        crate::llm::analyze_hermes(settings, customer, messages, "", &memory_lines, &style)?
    } else {
        crate::llm::analyze(settings, &key, customer, messages, "", &memory_lines, &style)?
    };
    Ok((analysis, model))
}

struct GenMeta {
    title: String,
    customer: String,
    fp: String,
    messages: Vec<ChatMessage>,
    model: String,
    started: Instant,
}

fn set_phase(phase: &str, detail: &str) {
    with_runtime(|rt| {
        rt.phase = phase.into();
        rt.detail = detail.into();
    });
}


/// Called when the user manually uses the app buttons; pause that customer's auto mode.
pub fn note_manual(customer: &str, text: &str) {
    let Ok(db) = open_db() else { return };
    let Some(b) = get_binding(&db, customer) else { return };
    if !b.auto || b.paused {
        return;
    }
    let reason = "检测到您手动操作，已暂停该客户的自动模式，请确认后手动恢复";
    let draft: String = text.chars().take(600).collect();
    pause_binding(&db, customer, reason, &draft, &b.handled_fp);
    let _ = add_audit(&db, &b.customer, &draft, "manual", "", "paused_manual", reason);
    with_runtime(|rt| rt.pending = None);
}

pub fn spawn_worker(app: AppHandle) {
    let _ = std::thread::Builder::new()
        .name("sidecar-auto".into())
        .spawn(move || worker_loop(app));
}

fn worker_loop(app: AppHandle) {
    let mut analyzing: Option<(GenMeta, Receiver<Result<Analysis, String>>)> = None;
    // (title, fingerprint, first_seen)
    let mut candidate: Option<(String, String, Instant)> = None;

    loop {
        std::thread::sleep(Duration::from_millis(200));
        let Ok(db) = open_db() else { continue };
        let settings = store::load_settings();
        let master = get_master(&db);
        let snap = crate::current_snapshot();
        let live = live_view(&snap);
        let cancel = with_runtime(|rt| std::mem::take(&mut rt.cancel_requested));

        if !master || !settings.enabled {
            if let Some(p) = with_runtime(|rt| rt.pending.take()) {
                set_handled(&db, &p.title, &p.fp);
                let _ = add_audit(
                    &db, &p.customer, &p.text, "auto", &p.model, "cancelled",
                    if master { "模型未启用" } else { "自动总开关或紧急停止" },
                );
            }
            if analyzing.is_some() {
                analyzing = None;
            }
            candidate = None;
            with_runtime(|rt| rt.generating_for = None);
            set_phase("stopped", "");
            continue;
        }

        if cancel {
            if let Some(p) = with_runtime(|rt| rt.pending.take()) {
                set_handled(&db, &p.title, &p.fp);
                let _ = add_audit(
                    &db, &p.customer, &p.text, "auto", &p.model, "cancelled",
                    "用户取消倒计时",
                );
                set_phase("idle", "已取消本轮自动发送");
                candidate = None;
                continue;
            }
        }

        // 1. Countdown queue for a generated reply.
        if let Some(p) = with_runtime(|rt| {
            rt.pending.as_ref().map(|p| {
                (p.title.clone(), p.customer.clone(), p.fp.clone(), p.text.clone(), p.model.clone(), p.send_at)
            })
        }) {
            let binding = get_binding(&db, &p.0);
            let still_valid = live
                .as_ref()
                .is_some_and(|l| {
                    l.title == p.0
                        && l.fp == p.2
                        && l.last_side == "peer"
                        && binding.as_ref().is_some_and(|b| b.auto && !b.paused)
                });
            if !still_valid {
                let new_peer_same = live.as_ref().is_some_and(|l| {
                    l.title == p.0 && l.fp != p.2 && l.last_side == "peer"
                });
                let manual_same = live.as_ref().is_some_and(|l| {
                    l.title == p.0 && l.last_side == "me" && l.fp != p.2 && l.last_text != p.3
                });
                with_runtime(|rt| rt.pending = None);
                if new_peer_same {
                    let _ = add_audit(
                        &db, &p.1, &p.3, "auto", &p.4, "cancelled",
                        "客户发来新消息，旧草稿作废并将重新生成",
                    );
                } else if manual_same {
                    let reason = "检测到您已手动处理，已暂停该客户自动模式；草稿已保留";
                    let live_fp = live.as_ref().map(|l| l.fp.as_str()).unwrap_or("");
                    pause_binding(&db, &p.0, reason, &p.3, live_fp);
                    let _ = add_audit(
                        &db, &p.1, &p.3, "auto", &p.4, "paused_manual", reason,
                    );
                    set_phase("paused", reason);
                } else {
                    set_handled(&db, &p.0, &p.2);
                    let _ = add_audit(
                        &db, &p.1, &p.3, "auto", &p.4, "cancelled",
                        "窗口、前台、身份或模式变化，取消发送",
                    );
                }
                candidate = None;
                continue;
            }
            if Instant::now() < p.5 {
                continue;
            }
            // Countdown elapsed: take the pending item and atomically fill + send.
            let _ = with_runtime(|rt| rt.pending.take());
            with_runtime(|rt| rt.generating_for = Some(p.1.clone()));
            set_phase("sending", "正在写入微信并发送…");
            let outcome = Desktop::auto_send(&app, &p.0, &p.3);
            with_runtime(|rt| rt.generating_for = None);
            match outcome {
                Ok(o) if o.status == "sent" => {
                    record_auto_sent(&db, &p.0, &p.2, &p.3);
                    let _ = add_audit(
                        &db, &p.1, &p.3, "auto", &p.4, "sent", &o.message,
                    );
                    set_phase("idle", "已自动发送");
                }
                Ok(o) if o.status == "sent_unverified" => {
                    pause_binding(&db, &p.0, &o.message, &p.3, &p.2);
                    let _ = add_audit(
                        &db, &p.1, &p.3, "auto", &p.4, "paused_send_unverified", &o.message,
                    );
                    set_phase("paused", &o.message);
                }
                Ok(o) => {
                    let occupied = o.status == "occupied";
                    let diag = o.diagnostic.unwrap_or_default();
                    let detail = if diag.is_empty() {
                        o.message.clone()
                    } else {
                        format!("{} ({})", o.message, diag)
                    };
                    if occupied {
                        let reason = "检测到您已在微信输入框输入内容，未覆盖；已暂停自动模式，草稿已保留";
                        pause_binding(&db, &p.0, reason, &p.3, &p.2);
                        let _ = add_audit(
                            &db, &p.1, &p.3, "auto", &p.4, "paused_manual", &detail,
                        );
                        set_phase("paused", reason);
                    } else {
                        pause_binding(&db, &p.0, &detail, &p.3, &p.2);
                        let _ = add_audit(
                            &db, &p.1, &p.3, "auto", &p.4, "paused_send_failed", &detail,
                        );
                        set_phase("paused", &detail);
                    }
                }
                Err(e) => {
                    pause_binding(&db, &p.0, &e, &p.3, &p.2);
                    let _ = add_audit(
                        &db, &p.1, &p.3, "auto", &p.4, "paused_send_failed", &e,
                    );
                    set_phase("paused", &e);
                }
            }
            candidate = None;
            continue;
        }

        // 2. In-flight model generation: poll without blocking the countdown/UI loop.
        if let Some((meta, rx)) = analyzing.take() {
            let binding = get_binding(&db, &meta.title);
            let valid = live.as_ref().is_some_and(|l| {
                l.title == meta.title
                    && l.fp == meta.fp
                    && l.last_side == "peer"
                    && binding.as_ref().is_some_and(|b| b.auto && !b.paused)
            });
            if !valid {
                with_runtime(|rt| rt.generating_for = None);
                if let Some(l) = live.as_ref().filter(|l| {
                    l.title == meta.title && l.last_side == "me" && l.fp != meta.fp
                        && l.last_text != binding.as_ref().map(|b| b.last_sent.clone()).unwrap_or_default()
                }) {
                    let reason = "检测到您已手动处理，已暂停该客户自动模式";
                    pause_binding(&db, &meta.title, reason, "", &l.fp);
                    let _ = add_audit(
                        &db, &meta.customer, "", "auto", &meta.model, "paused_manual", reason,
                    );
                    set_phase("paused", reason);
                } else {
                    set_phase("idle", "");
                }
                candidate = None;
                continue;
            }
            match rx.try_recv() {
                Ok(Ok(analysis)) => {
                    with_runtime(|rt| rt.generating_for = None);
                    match decide_auto(&meta.messages, &analysis) {
                        AutoDecision::Send(text) => {
                            let send_at = Instant::now() + CANCEL_WINDOW;
                            with_runtime(|rt| {
                                rt.pending = Some(RuntimePending {
                                    title: meta.title.clone(),
                                    customer: meta.customer.clone(),
                                    fp: meta.fp.clone(),
                                    text: text.clone(),
                                    model: meta.model.clone(),
                                    send_at,
                                });
                                rt.phase = "countdown".into();
                                rt.detail = "5 秒后可自动发送，可取消".into();
                            });
                            candidate = None;
                        }
                        AutoDecision::Pause { code, reason, draft } => {
                            pause_binding(&db, &meta.title, &reason, &draft, &meta.fp);
                            let _ = add_audit(
                                &db, &meta.customer, &draft, "auto", &meta.model,
                                &format!("paused_{code}"), &reason,
                            );
                            set_phase("paused", &reason);
                            candidate = None;
                        }
                    }
                }
                Ok(Err(err)) => {
                    with_runtime(|rt| rt.generating_for = None);
                    pause_binding(&db, &meta.title, &err, "", &meta.fp);
                    let _ = add_audit(
                        &db, &meta.customer, "", "auto", &meta.model,
                        "paused_model_failed", &err,
                    );
                    set_phase("paused", &err);
                    candidate = None;
                }
                Err(TryRecvError::Empty) => {
                    if meta.started.elapsed() > GENERATE_TIMEOUT {
                        with_runtime(|rt| rt.generating_for = None);
                        let reason = "模型生成超时（130 秒），已暂停自动模式，请手动恢复";
                        pause_binding(&db, &meta.title, reason, "", &meta.fp);
                        let _ = add_audit(
                            &db, &meta.customer, "", "auto", &meta.model,
                            "paused_model_failed", reason,
                        );
                        set_phase("paused", reason);
                        candidate = None;
                    } else {
                        analyzing = Some((meta, rx));
                    }
                }
                Err(TryRecvError::Disconnected) => {
                    with_runtime(|rt| rt.generating_for = None);
                    let reason = "模型生成任务异常结束，已暂停自动模式，请手动恢复";
                    pause_binding(&db, &meta.title, reason, "", &meta.fp);
                    let _ = add_audit(
                        &db, &meta.customer, "", "auto", &meta.model,
                        "paused_model_failed", reason,
                    );
                    set_phase("paused", reason);
                    candidate = None;
                }
            }
            continue;
        }

        // 3. New inbound customer message -> 2 second debounce -> generate.
        let Some(l) = live.as_ref() else {
            candidate = None;
            set_phase("idle", "");
            continue;
        };
        let Some(binding) = get_binding(&db, &l.title) else {
            candidate = None;
            set_phase("idle", "");
            continue;
        };
        if !binding.auto || binding.paused {
            candidate = None;
            set_phase("idle", "");
            continue;
        }
        // Our own sent message may be recognized with either direction; never auto-reply to it.
        if !binding.last_sent.is_empty() && l.last_text == binding.last_sent {
            set_handled(&db, &l.title, &l.fp);
            candidate = None;
            set_phase("idle", "");
            continue;
        }
        if l.last_side != "peer" {
            if l.last_side == "me" && binding.handled_fp != l.fp {
                if binding.last_sent.is_empty() || l.last_text != binding.last_sent {
                    let reason = "检测到您已手动处理，已暂停该客户自动模式";
                    pause_binding(&db, &l.title, reason, "", &l.fp);
                    let _ = add_audit(
                        &db, &binding.customer, "", "auto", "", "paused_manual", reason,
                    );
                    set_phase("paused", reason);
                } else {
                    set_handled(&db, &l.title, &l.fp);
                    clear_last_sent(&db, &l.title);
                }
            }
            candidate = None;
            continue;
        }
        if l.fp == binding.handled_fp || l.messages.is_empty() {
            candidate = None;
            set_phase("idle", "");
            continue;
        }
        let ready = match candidate.as_ref() {
            Some((t, fp, since)) if t == &l.title && fp == &l.fp => since.elapsed() >= DEBOUNCE,
            _ => false,
        };
        if ready {
            candidate = None;
            let (tx, rx) = channel();
            let meta = GenMeta {
                title: l.title.clone(),
                customer: binding.customer.clone(),
                fp: l.fp.clone(),
                messages: l.messages.clone(),
                model: String::new(),
                started: Instant::now(),
            };
            clear_last_sent(&db, &l.title);
            let settings_clone = settings.clone();
            let customer = binding.customer.clone();
            let messages = l.messages.clone();
            with_runtime(|rt| rt.generating_for = Some(binding.customer.clone()));
            set_phase("generating", "正在生成回复…");
            std::thread::spawn(move || {
                let result = generate_reply(&settings_clone, &customer, &messages)
                    .map(|(a, _)| a);
                let _ = tx.send(result);
            });
            // Model label for audit is derived after completion by settings; store current label.
            let model_label = if settings.hermes_enabled {
                format!("hermes:{}", settings.hermes_skill)
            } else {
                format!("cloud:{}", settings.model)
            };
            analyzing = Some((
                GenMeta {
                    model: model_label,
                    ..meta
                },
                rx,
            ));
        } else if !candidate
            .as_ref()
            .is_some_and(|(t, fp, _)| t == &l.title && fp == &l.fp)
        {
            candidate = Some((l.title.clone(), l.fp.clone(), Instant::now()));
            set_phase("debouncing", "收到新消息，等待 2 秒确认没有连续消息…");
        }
        // If title changed, ensure old in-flight work is dropped (already checked above).
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::llm::{Emotion, Budget, Reply, Replies};

    fn temp_db(tag: &str) -> (Db, std::path::PathBuf) {
        let p = std::env::temp_dir().join(format!(
            "sidecar-auto-{}-{}.db",
            std::process::id(),
            tag
        ));
        let _ = std::fs::remove_file(&p);
        (init(p.to_str().unwrap()).unwrap(), p)
    }

    fn analysis(recommend: &str, risk: &str) -> Analysis {
        Analysis {
            needs: vec![],
            emotion: Emotion::default(),
            budget: Budget::default(),
            missing: vec![],
            risk: risk.into(),
            replies: Replies {
                recommend: Reply {
                    text: recommend.into(),
                    basis: String::new(),
                },
                empathize: Reply {
                    text: "共情".into(),
                    basis: String::new(),
                },
                advance: Reply {
                    text: "推进".into(),
                    basis: String::new(),
                },
            },
        }
    }
    fn msg(side: &str, text: &str) -> Vec<ChatMessage> {
        vec![ChatMessage {
            side: side.into(),
            text: text.into(),
        }]
    }

    #[test]
    fn master_binding_pause_resume_and_audit_are_persistent() {
        let (db, path) = temp_db("state");
        assert!(!get_master(&db));
        set_master(&db, true).unwrap();
        assert!(get_master(&db));
        bind_customer(&db, "林晓晴", "林小姐").unwrap();
        let b = get_binding(&db, "林晓晴").unwrap();
        assert_eq!(b.customer, "林小姐");
        assert!(!b.auto && !b.paused);
        set_auto(&db, "林晓晴", true).unwrap();
        set_handled(&db, "林晓晴", "fp1");
        pause_binding(&db, "林晓晴", "价格需人工确认", "草稿", "fp2");
        let p = get_binding(&db, "林晓晴").unwrap();
        assert!(p.paused && p.auto);
        assert_eq!(p.draft, "草稿");
        assert_eq!(p.handled_fp, "fp2");
        // New alias is a different identity and starts disabled/unpaused.
        bind_customer(&db, "林晓晴", "林晓晴本人").unwrap();
        let r = get_binding(&db, "林晓晴").unwrap();
        assert_eq!(r.customer, "林晓晴本人");
        assert!(!r.auto && !r.paused && r.handled_fp.is_empty());
        pause_binding(&db, "林晓晴", "失败", "草稿2", "fp3");
        resume_binding(&db, "林晓晴").unwrap();
        let rr = get_binding(&db, "林晓晴").unwrap();
        assert!(rr.auto && !rr.paused && rr.pause_reason.is_empty() && rr.draft.is_empty());
        assert_eq!(rr.handled_fp, "fp3");
        add_audit(&db, "林小姐", "回复", "auto", "cloud:mock", "sent", "ok").unwrap();
        add_audit(&db, "林小姐", "草稿", "auto", "hermes:x", "paused_high_risk", "价格").unwrap();
        let rows = all_audit(&db);
        assert_eq!(rows.len(), 2);
        let json = format_audit(&rows, "json").unwrap();
        assert!(json.contains("paused_high_risk"));
        let csv = format_audit(&rows, "csv").unwrap();
        assert!(csv.starts_with("时间,客户,内容,类型,模型,结果,说明"));
        assert!(csv.contains("林小姐"));
        clear_audit(&db).unwrap();
        assert!(all_audit(&db).is_empty());
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn policy_allows_safe_reply_and_pauses_high_risk_or_promises() {
        let a = analysis("明白，我先帮您确认一下具体情况。", "");
        assert_eq!(
            decide_auto(&msg("peer", "保修大概怎么处理"), &a),
            AutoDecision::Send("明白，我先帮您确认一下具体情况。".into())
        );
        for risky in [
            "这个多少钱",
            "能便宜点吗，有折扣吗",
            "什么时候发货",
            "我要退款",
            "合同怎么签",
            "账号安全吗",
        ] {
            match decide_auto(&msg("peer", risky), &a) {
                AutoDecision::Pause { code, draft, .. } => {
                    assert_eq!(code, "high_risk", "input: {risky}");
                    assert_eq!(draft, "明白，我先帮您确认一下具体情况。");
                }
                _ => panic!("expected pause for {risky}"),
            }
        }
        match decide_auto(&msg("peer", "你好"), &analysis("好的", "需要核实价格")) {
            AutoDecision::Pause { code, .. } => assert_eq!(code, "high_risk"),
            _ => panic!("model risk must pause"),
        }
        match decide_auto(&msg("peer", "你好"), &analysis("这款报价 299 元，明天发货。", "")) {
            AutoDecision::Pause { code, draft, .. } => {
                assert_eq!(code, "invalid_reply");
                assert!(draft.contains("299"));
            }
            _ => panic!("quote must pause"),
        }
        match decide_auto(&msg("peer", "你好"), &analysis("您还在吗？需要我做什么？", "")) {
            AutoDecision::Pause { code, .. } => assert_eq!(code, "invalid_reply"),
            _ => panic!("multiple questions must pause"),
        }
        match decide_auto(&msg("peer", "你好"), &analysis("   ", "")) {
            AutoDecision::Pause { code, .. } => assert_eq!(code, "invalid_reply"),
            _ => panic!("empty draft must pause"),
        }
    }

    #[test]
    fn fingerprint_tracks_messages_and_risk_empty_variants() {
        let a = msg("peer", "你好");
        let b = msg("peer", "你好！");
        assert_ne!(conversation_fp(&a), conversation_fp(&b));
        let mut same = a.clone();
        same.push(ChatMessage {
            side: "me".into(),
            text: "在的".into(),
        });
        assert_ne!(conversation_fp(&a), conversation_fp(&same));
        for empty in ["", "无", "暂无。", "无风险", "none", "N/A"] {
            assert!(risk_is_empty(empty));
        }
        assert!(!risk_is_empty("需要核实"));
    }
}
