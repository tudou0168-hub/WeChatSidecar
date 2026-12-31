use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};

pub const SERVICE: &str = "local.sidecar.chatdesk.model";
const ACCOUNT: &str = "api-key";

#[derive(Deserialize, Serialize, Clone, Debug, PartialEq)]
#[serde(default)]
pub struct Settings {
    pub endpoint: String,
    pub model: String,
    pub enabled: bool,
    pub style_learning: bool,
    pub hermes_enabled: bool,
    pub hermes_skill: String,
    pub auto_generate: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            endpoint: "https://api.openai.com/v1".into(),
            model: "gpt-4o-mini".into(),
            enabled: false,
            style_learning: false,
            hermes_enabled: false,
            hermes_skill: "wechat-sales-reply".into(),
            auto_generate: false,
        }
    }
}

impl Settings {
    pub fn validate(&self) -> Result<(), String> {
        if self.hermes_enabled {
            let skill = self.hermes_skill.trim();
            if skill.is_empty()
                || skill.len() > 80
                || !skill
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
            {
                return Err("Hermes 技能名称只能包含字母、数字、-、_、.，且不能为空".into());
            }
            return Ok(());
        }
        let e = self.endpoint.trim();
        if !(e.starts_with("http://") || e.starts_with("https://")) || e.len() > 500 {
            return Err("模型地址需以 http:// 或 https:// 开头".into());
        }
        if e.contains(char::is_whitespace) {
            return Err("模型地址格式不正确".into());
        }
        let m = self.model.trim();
        if m.is_empty() || m.len() > 120 || m.contains('\n') {
            return Err("请填写模型名称".into());
        }
        Ok(())
    }
}

#[derive(Serialize, Clone, Debug)]
pub struct SettingsView {
    pub endpoint: String,
    pub model: String,
    pub enabled: bool,
    pub style_learning: bool,
    pub hermes_enabled: bool,
    pub hermes_skill: String,
    pub auto_generate: bool,
    pub has_key: bool,
}

pub fn data_dir() -> PathBuf {
    if let Ok(d) = std::env::var("SIDECAR_DATA_DIR") {
        return PathBuf::from(d);
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home)
        .join("Library")
        .join("Application Support")
        .join("local.sidecar.chatdesk")
}

fn settings_path() -> PathBuf {
    data_dir().join("settings.json")
}

pub fn load_settings() -> Settings {
    fs::read_to_string(settings_path())
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .filter(|s: &Settings| s.validate().is_ok())
        .unwrap_or_default()
}

pub fn save_settings(s: &Settings) -> Result<(), String> {
    s.validate()?;
    let dir = data_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("无法创建设置目录：{e}"))?;
    let path = settings_path();
    let tmp = path.with_extension("json.tmp");
    let json = serde_json::to_string_pretty(s).map_err(|e| e.to_string())?;
    fs::write(&tmp, json).map_err(|e| format!("无法保存设置：{e}"))?;
    fs::rename(&tmp, &path).map_err(|e| format!("无法保存设置：{e}"))?;
    Ok(())
}

pub fn settings_with_key(s: &Settings) -> SettingsView {
    SettingsView {
        endpoint: s.endpoint.clone(),
        model: s.model.clone(),
        enabled: s.enabled,
        style_learning: s.style_learning,
        hermes_enabled: s.hermes_enabled,
        hermes_skill: s.hermes_skill.clone(),
        auto_generate: s.auto_generate,
        has_key: keychain_get().is_some(),
    }
}

fn keychain_cmd(args: &[&str]) -> Result<String, String> {
    let out = Command::new("/usr/bin/security")
        .args(args)
        .output()
        .map_err(|e| format!("无法访问系统钥匙串：{e}"))?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

pub fn keychain_get() -> Option<String> {
    keychain_cmd(&[
        "find-generic-password",
        "-s",
        SERVICE,
        "-a",
        ACCOUNT,
        "-w",
    ])
    .ok()
    .filter(|s| !s.is_empty())
}

pub fn keychain_set(key: &str) -> Result<(), String> {
    let key = key.trim();
    if key.is_empty() {
        return Err("密钥不能为空".into());
    }
    if key.contains('\n') || key.contains('\r') {
        return Err("密钥格式不正确".into());
    }
    // Feed the command through stdin so the key never appears in process arguments.
    let escaped = key.replace('\\', "\\\\").replace('"', "\\\"");
    let cmd = format!(
        "add-generic-password -U -s {} -a {} -w \"{}\"\n",
        SERVICE,
        ACCOUNT,
        escaped
    );
    let mut child = Command::new("/usr/bin/security")
        .arg("-i")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("无法访问系统钥匙串：{e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(cmd.as_bytes())
            .map_err(|e| format!("无法写入钥匙串：{e}"))?;
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(format!(
            "保存到系统钥匙串失败：{}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(())
}

pub fn keychain_delete() -> Result<(), String> {
    let out = Command::new("/usr/bin/security")
        .args(["delete-generic-password", "-s", SERVICE, "-a", ACCOUNT])
        .output()
        .map_err(|e| format!("无法访问系统钥匙串：{e}"))?;
    // Already absent is fine.
    if out.status.success() || String::from_utf8_lossy(&out.stderr).contains("could not be found") {
        Ok(())
    } else {
        Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_bad_endpoint_and_accepts_http() {
        let mut s = Settings::default();
        s.endpoint = "file:///etc/passwd".into();
        assert!(s.validate().is_err());
        s.endpoint = " http://127.0.0.1:1234/v1 ".into();
        s.model = "local-model".into();
        assert!(s.validate().is_ok());
        s.model = " ".into();
        assert!(s.validate().is_err());
        let mut h = Settings::default();
        h.enabled = true;
        h.hermes_enabled = true;
        h.endpoint = "".into();
        h.model = "".into();
        assert!(h.validate().is_ok());
        h.hermes_skill = "bad skill;rm".into();
        assert!(h.validate().is_err());
        h.hermes_skill = "wechat-sales-reply".into();
        let json = serde_json::to_string(&h).unwrap();
        let back: Settings = serde_json::from_str(&json).unwrap();
        assert!(back.hermes_enabled);
        assert_eq!(back.hermes_skill, "wechat-sales-reply");
    }
}
