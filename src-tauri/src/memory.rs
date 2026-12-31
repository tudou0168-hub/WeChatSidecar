use crate::sqlite::Db;
use serde::Serialize;

pub const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS customers (
  id INTEGER PRIMARY KEY,
  name TEXT UNIQUE NOT NULL,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY,
  customer_id INTEGER NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
  side TEXT NOT NULL,
  text TEXT NOT NULL,
  ts TEXT NOT NULL DEFAULT '',
  source TEXT NOT NULL DEFAULT 'import'
);
CREATE INDEX IF NOT EXISTS idx_messages_customer ON messages(customer_id);
CREATE TABLE IF NOT EXISTS notes (
  id INTEGER PRIMARY KEY,
  customer_id INTEGER NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
  kind TEXT NOT NULL,
  text TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  UNIQUE(customer_id, kind, text)
);
CREATE TABLE IF NOT EXISTS style_samples (
  id INTEGER PRIMARY KEY,
  text TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
"#;

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct MemoryItem {
    pub customer: String,
    pub kind: String,
    pub side: String,
    pub text: String,
    pub status: String,
    pub ts: String,
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct ImportResult {
    pub customers: usize,
    pub messages: usize,
    pub notes: usize,
}

#[derive(Default)]
struct Parsed {
    rows: Vec<Raw>,
    notes: Vec<RawNote>,
}
struct Raw {
    customer: String,
    side: String,
    text: String,
    ts: String,
}
struct RawNote {
    customer: String,
    kind: String,
    text: String,
    status: String,
}

pub fn init(path: &str) -> Result<Db, String> {
    let db = Db::open(path)?;
    db.exec(SCHEMA)?;
    Ok(db)
}

fn norm_side(s: &str) -> String {
    let t = s.trim().to_ascii_lowercase();
    match t.as_str() {
        "me" | "我" | "本人" | "销售" | "销售方" | "我方" => "me".into(),
        "peer" | "对方" | "客户" | "ta" | "他" | "她" => "peer".into(),
        _ => "unknown".into(),
    }
}

fn is_promise(text: &str) -> bool {
    const CUES: [&str; 14] = [
        "答应", "承诺", "保证", "说好", "我会", "我们会", "一定", "回头给", "下周给", "明天给",
        "之前说", "约好", "答复", "明天",
    ];
    CUES.iter().any(|c| text.contains(c))
}
fn split_md_note(customer: &str, line: &str) -> Option<RawNote> {
    let text = line.trim_start_matches(|c: char| {
        c == '-' || c == '*' || c == ' ' || c == '\t' || c == '•'
    });
    let rest = text
        .strip_prefix("事实：")
        .or_else(|| text.strip_prefix("事实:"))?;
    if rest.trim().is_empty() {
        return None;
    }
    Some(RawNote {
        customer: customer.into(),
        kind: "fact".into(),
        text: rest.trim().into(),
        status: String::new(),
    })
}
fn split_md_promise(customer: &str, line: &str) -> Option<RawNote> {
    let text = line.trim_start_matches(|c: char| {
        c == '-' || c == '*' || c == ' ' || c == '\t' || c == '•'
    });
    let rest = text
        .strip_prefix("承诺：")
        .or_else(|| text.strip_prefix("承诺:"))?;
    if rest.trim().is_empty() {
        return None;
    }
    Some(RawNote {
        customer: customer.into(),
        kind: "promise".into(),
        text: rest.trim().into(),
        status: "open".into(),
    })
}

fn parse_markdown(text: &str) -> Parsed {
    let mut out = Parsed::default();
    let mut customer = String::new();
    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(rest) = line.strip_prefix('#') {
            let name = rest.trim_start_matches('#').trim();
            if !name.is_empty() {
                customer = name.to_string();
            }
            continue;
        }
        if customer.is_empty() {
            continue;
        }
        if let Some(n) = split_md_note(&customer, line) {
            out.notes.push(n);
            continue;
        }
        if let Some(n) = split_md_promise(&customer, line) {
            out.notes.push(n);
            continue;
        }
        let cleaned = line.trim_start_matches('-').trim();
        let pairs: [(&str, &str); 10] = [
            ("对方：", "peer"),
            ("对方:", "peer"),
            ("客户：", "peer"),
            ("客户:", "peer"),
            ("我：", "me"),
            ("我:", "me"),
            ("本人：", "me"),
            ("本人:", "me"),
            ("销售：", "me"),
            ("销售:", "me"),
        ];
        for (prefix, side) in pairs {
            if let Some(t) = cleaned.strip_prefix(prefix) {
                let t = t.trim();
                if !t.is_empty() {
                    out.rows.push(Raw {
                        customer: customer.clone(),
                        side: side.into(),
                        text: t.into(),
                        ts: String::new(),
                    });
                }
                break;
            }
        }
    }
    out
}

fn csv_fields(line: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut quoted = false;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if quoted {
            if c == '"' {
                if chars.peek() == Some(&'"') {
                    cur.push('"');
                    chars.next();
                } else {
                    quoted = false;
                }
            } else {
                cur.push(c);
            }
        } else if c == '"' {
            quoted = true;
        } else if c == ',' {
            out.push(std::mem::take(&mut cur));
        } else {
            cur.push(c);
        }
    }
    out.push(cur);
    out.into_iter().map(|s| s.trim().to_string()).collect()
}

fn parse_csv(text: &str) -> Parsed {
    let mut out = Parsed::default();
    let mut lines = text.lines().filter(|l| !l.trim().is_empty());
    let Some(header) = lines.next() else {
        return out;
    };
    let cols = csv_fields(header);
    let idx = |names: &[&str]| {
        cols.iter().position(|c| {
            let c = c.trim().to_ascii_lowercase();
            names.iter().any(|n| c == *n)
        })
    };
    let ci = idx(&["customer", "name", "客户", "客户名"]);
    let si = idx(&["side", "speaker", "发言方", "方向"]);
    let ti = idx(&["text", "content", "内容", "消息"]);
    let di = idx(&["time", "ts", "date", "时间"]);
    let (Some(ci), Some(si), Some(ti)) = (ci, si, ti) else {
        return out;
    };
    for line in lines {
        let f = csv_fields(line);
        let get = |i: Option<usize>| i.and_then(|i| f.get(i)).cloned().unwrap_or_default();
        let customer = f.get(ci).cloned().unwrap_or_default().trim().to_string();
        let text = f.get(ti).cloned().unwrap_or_default().trim().to_string();
        if customer.is_empty() || text.is_empty() {
            continue;
        }
        out.rows.push(Raw {
            customer,
            side: norm_side(&get(Some(si))),
            text,
            ts: get(di),
        });
    }
    out
}

fn parse_json(text: &str) -> Result<Parsed, String> {
    let v: serde_json::Value =
        serde_json::from_str(text).map_err(|e| format!("JSON 解析失败：{e}"))?;
    let mut out = Parsed::default();
    let entries = v
        .get("customers")
        .and_then(|c| c.as_array())
        .or_else(|| v.as_array())
        .cloned()
        .unwrap_or_else(|| vec![v.clone()]);
    for e in entries {
        let customer = e
            .get("customer")
            .or_else(|| e.get("name"))
            .or_else(|| e.get("title"))
            .or_else(|| e.get("客户"))
            .and_then(|x| x.as_str())
            .unwrap_or("未命名客户")
            .trim()
            .to_string();
        let push_note = |out: &mut Parsed, kind: &str, text: &str, status: &str| {
            if !text.trim().is_empty() {
                out.notes.push(RawNote {
                    customer: customer.clone(),
                    kind: kind.into(),
                    text: text.trim().into(),
                    status: status.into(),
                });
            }
        };
        if let Some(facts) = e.get("facts").and_then(|x| x.as_array()) {
            for f in facts {
                if let Some(s) = f.as_str() {
                    push_note(&mut out, "fact", s, "");
                }
            }
        }
        if let Some(promises) = e.get("promises").and_then(|x| x.as_array()) {
            for p in promises {
                if let Some(s) = p.as_str() {
                    push_note(&mut out, "promise", s, "open");
                } else if let Some(obj) = p.as_object() {
                    let t = obj.get("text").and_then(|x| x.as_str()).unwrap_or("");
                    let st = obj.get("status").and_then(|x| x.as_str()).unwrap_or("open");
                    push_note(&mut out, "promise", t, st);
                }
            }
        }
        if let Some(messages) = e.get("messages").and_then(|x| x.as_array()) {
            for m in messages {
                let text = m.get("text").and_then(|x| x.as_str()).unwrap_or("").trim();
                if text.is_empty() {
                    continue;
                }
                let side = m
                    .get("side")
                    .and_then(|x| x.as_str())
                    .unwrap_or("unknown");
                let ts = m
                    .get("time")
                    .or_else(|| m.get("ts"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("");
                out.rows.push(Raw {
                    customer: customer.clone(),
                    side: norm_side(side),
                    text: text.into(),
                    ts: ts.into(),
                });
            }
        } else {
            let text = e
                .get("text")
                .or_else(|| e.get("content"))
                .or_else(|| e.get("内容"))
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim();
            if !text.is_empty() {
                let side = e
                    .get("side")
                    .or_else(|| e.get("speaker"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("unknown");
                let ts = e
                    .get("time")
                    .or_else(|| e.get("ts"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("");
                out.rows.push(Raw {
                    customer,
                    side: norm_side(side),
                    text: text.into(),
                    ts: ts.into(),
                });
            }
        }
    }
    Ok(out)
}

fn customer_id(db: &Db, name: &str) -> Result<i64, String> {
    db.run(
        "INSERT INTO customers(name) VALUES(?) ON CONFLICT(name) DO NOTHING",
        &[name],
    )?;
    let rows = db.query("SELECT id FROM customers WHERE name = ?", &[name])?;
    rows.first()
        .and_then(|r| r.first())
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| "无法创建客户记录".to_string())
}

pub fn import_into(db: &Db, format: &str, text: &str) -> Result<ImportResult, String> {
    if text.len() > 20 * 1024 * 1024 {
        return Err("文件超过 20MB，请拆分后再导入".into());
    }
    let parsed = match format {
        "json" => parse_json(text)?,
        "csv" => parse_csv(text),
        "md" | "markdown" => parse_markdown(text),
        _ => return Err("仅支持 JSON、CSV 或 Markdown".into()),
    };
    let mut customers = std::collections::BTreeSet::new();
    let mut messages = 0;
    let mut notes = 0;
    db.exec("BEGIN")?;
    let result = (|| -> Result<(), String> {
        for r in &parsed.rows {
            let cid = customer_id(db, &r.customer)?;
            let exists = db.query(
                "SELECT 1 FROM messages WHERE customer_id=? AND side=? AND text=? AND ts=? LIMIT 1",
                &[&cid.to_string(), &r.side, &r.text, &r.ts],
            )?;
            if exists.is_empty() {
                db.run(
                    "INSERT INTO messages(customer_id, side, text, ts) VALUES(?,?,?,?)",
                    &[&cid.to_string(), &r.side, &r.text, &r.ts],
                )?;
                messages += 1;
            }
            if is_promise(&r.text) && add_note_raw(db, &cid.to_string(), "promise", &r.text, "open")? {
                notes += 1;
            }
            customers.insert(r.customer.clone());
        }
        for n in &parsed.notes {
            let cid = customer_id(db, &n.customer)?;
            let status: &str = if n.kind == "promise" && n.status.is_empty() {
                "open"
            } else {
                n.status.as_str()
            };
            let kind = if n.kind == "promise" {
                "promise"
            } else if n.kind == "fact" {
                "fact"
            } else {
                continue;
            };
            if add_note_raw(db, &cid.to_string(), kind, &n.text, status)? {
                notes += 1;
            }
            customers.insert(n.customer.clone());
        }
        Ok(())
    })();
    match result {
        Ok(()) => {
            db.exec("COMMIT")?;
            Ok(ImportResult {
                customers: customers.len(),
                messages,
                notes,
            })
        }
        Err(e) => {
            let _ = db.exec("ROLLBACK");
            Err(e)
        }
    }
}

fn add_note_raw(
    db: &Db,
    cid: &str,
    kind: &str,
    text: &str,
    status: &str,
) -> Result<bool, String> {
    let before = db.query(
        "SELECT 1 FROM notes WHERE customer_id=? AND kind=? AND text=? LIMIT 1",
        &[cid, kind, text],
    )?;
    if !before.is_empty() {
        return Ok(false);
    }
    db.run(
        "INSERT INTO notes(customer_id, kind, text, status) VALUES(?,?,?,?)",
        &[cid, kind, text, status],
    )?;
    Ok(true)
}

pub fn add_note(db: &Db, customer: &str, kind: &str, text: &str, status: &str) -> Result<bool, String> {
    let customer = customer.trim();
    let text = text.trim();
    if customer.is_empty() || text.is_empty() {
        return Err("客户和内容不能为空".into());
    }
    if kind != "fact" && kind != "promise" {
        return Err("类型只能是事实或承诺".into());
    }
    let cid = customer_id(db, customer)?;
    let st = if kind == "promise" && status.is_empty() {
        "open"
    } else {
        status
    };
    add_note_raw(db, &cid.to_string(), kind, text, st)
}

pub fn customers(db: &Db) -> Result<Vec<String>, String> {
    Ok(db
        .query("SELECT name FROM customers ORDER BY name", &[])?
        .into_iter()
        .filter_map(|r| r.into_iter().next())
        .collect())
}

pub fn open_promises(db: &Db, customer: Option<&str>) -> Result<Vec<MemoryItem>, String> {
    let rows = match customer {
        Some(c) if !c.trim().is_empty() => db.query(
            "SELECT c.name, n.kind, n.text, n.status, n.created_at FROM notes n JOIN customers c ON c.id=n.customer_id WHERE n.kind='promise' AND n.status='open' AND c.name=? ORDER BY n.id DESC",
            &[c.trim()],
        )?,
        _ => db.query(
            "SELECT c.name, n.kind, n.text, n.status, n.created_at FROM notes n JOIN customers c ON c.id=n.customer_id WHERE n.kind='promise' AND n.status='open' ORDER BY n.id DESC",
            &[],
        )?,
    };
    Ok(rows
        .into_iter()
        .map(|r| MemoryItem {
            customer: r.first().cloned().unwrap_or_default(),
            kind: r.get(1).cloned().unwrap_or_default(),
            side: String::new(),
            text: r.get(2).cloned().unwrap_or_default(),
            status: r.get(3).cloned().unwrap_or_default(),
            ts: r.get(4).cloned().unwrap_or_default(),
        })
        .collect())
}

pub fn search(db: &Db, query: &str, customer: Option<&str>) -> Result<Vec<MemoryItem>, String> {
    let q = query.trim();
    let like = format!("%{}%", q.replace('%', "\\%").replace('_', "\\_"));
    let cust = customer.unwrap_or("").trim().to_string();
    let mut out = Vec::new();
    let msg_rows = db.query(
        "SELECT c.name, m.side, m.text, m.ts FROM messages m JOIN customers c ON c.id=m.customer_id WHERE m.text LIKE ? ESCAPE '\\' AND (?='' OR c.name=?) ORDER BY m.id DESC LIMIT 60",
        &[&like, &cust, &cust],
    )?;
    for r in msg_rows {
        out.push(MemoryItem {
            customer: r[0].clone(),
            kind: "message".into(),
            side: r[1].clone(),
            text: r[2].clone(),
            status: String::new(),
            ts: r[3].clone(),
        });
    }
    let note_rows = db.query(
        "SELECT c.name, n.kind, n.text, n.status, n.created_at FROM notes n JOIN customers c ON c.id=n.customer_id WHERE n.text LIKE ? ESCAPE '\\' AND (?='' OR c.name=?) ORDER BY n.id DESC LIMIT 60",
        &[&like, &cust, &cust],
    )?;
    for r in note_rows {
        out.push(MemoryItem {
            customer: r[0].clone(),
            kind: r[1].clone(),
            side: String::new(),
            text: r[2].clone(),
            status: r[3].clone(),
            ts: r[4].clone(),
        });
    }
    Ok(out)
}

pub fn facts_for(db: &Db, customer: &str) -> Result<Vec<MemoryItem>, String> {
    let rows = db.query(
        "SELECT c.name, n.kind, n.text, n.status, n.created_at FROM notes n JOIN customers c ON c.id=n.customer_id WHERE c.name=? AND n.kind='fact' ORDER BY n.id DESC LIMIT 30",
        &[customer.trim()],
    )?;
    Ok(rows
        .into_iter()
        .map(|r| MemoryItem {
            customer: r[0].clone(),
            kind: r[1].clone(),
            side: String::new(),
            text: r[2].clone(),
            status: r[3].clone(),
            ts: r[4].clone(),
        })
        .collect())
}

pub fn remember_style(db: &Db, text: &str) -> Result<(), String> {
    let text = text.trim();
    if text.is_empty() {
        return Err("内容不能为空".into());
    }
    db.run(
        "INSERT INTO style_samples(text) VALUES(?) ON CONFLICT(text) DO NOTHING",
        &[text],
    )?;
    Ok(())
}

pub fn style_samples(db: &Db) -> Result<Vec<String>, String> {
    Ok(db
        .query("SELECT text FROM style_samples ORDER BY id DESC LIMIT 8", &[])?
        .into_iter()
        .filter_map(|r| r.into_iter().next())
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_db(tag: &str) -> (Db, std::path::PathBuf) {
        let p = std::env::temp_dir().join(format!("sidecar-mem-{}-{}.db", std::process::id(), tag));
        let _ = std::fs::remove_file(&p);
        (init(p.to_str().unwrap()).unwrap(), p)
    }

    #[test]
    fn imports_json_csv_md_and_finds_open_promises() {
        let (db, path) = temp_db("imports");
        let json = r#"[{"customer":"林晓晴","facts":["需要三台设备"],"messages":[{"side":"peer","text":"周五前能到吗？"},{"side":"me","text":"我答应周五前给您答复"}]}]"#;
        let r = import_into(&db, "json", json).unwrap();
        assert_eq!(r.customers, 1);
        assert_eq!(r.messages, 2);
        assert_eq!(r.notes, 2);
        // Re-import is idempotent.
        let again = import_into(&db, "json", json).unwrap();
        assert_eq!(again.messages, 0);
        assert_eq!(again.notes, 0);
        let promises = open_promises(&db, Some("林晓晴")).unwrap();
        assert_eq!(promises.len(), 1);
        assert!(promises[0].text.contains("周五"));

        let csv = "客户,发言方,内容,时间\n陈明远,对方,\"你好, 想问问售后\",2026-01-01\n陈明远,我,我明天给您答复,2026-01-01\n";
        let r = import_into(&db, "csv", csv).unwrap();
        assert_eq!(r.messages, 2);
        assert_eq!(r.notes, 1);

        let md = "# 周小雨\n对方：上次报价还有效吗\n我：我再确认一下\n- 事实：准备订三台\n- 承诺：周四前回报价\n";
        let r = import_into(&db, "md", md).unwrap();
        assert_eq!(r.messages, 2);
        assert_eq!(r.notes, 2);

        let hits = search(&db, "报价", None).unwrap();
        assert!(hits.iter().any(|h| h.customer == "周小雨"));
        let facts = facts_for(&db, "周小雨").unwrap();
        assert_eq!(facts.len(), 1);
        assert_eq!(open_promises(&db, None).unwrap().len(), 3);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn style_samples_are_opt_in_storage() {
        let (db, path) = temp_db("style");
        remember_style(&db, "您好，我先帮您确认一下").unwrap();
        remember_style(&db, "您好，我先帮您确认一下").unwrap();
        assert_eq!(style_samples(&db).unwrap().len(), 1);
        let _ = std::fs::remove_file(path);
    }
}
