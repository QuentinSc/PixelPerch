//! The Pulse tab: live status for AI quotas, T3 Code (Windows/WSL) and PC/WSL2
//! health, fed from a local `data\pulse.json` file written by an external collector.

pub mod panel;

use std::collections::HashSet;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::Deserialize;
use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
use windows::Win32::System::Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock};
use windows::Win32::System::Threading::CREATE_NO_WINDOW;
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{HSTRING, w};

use crate::config::Rgba;
use crate::popups::PopupKind;

const CF_UNICODETEXT: u32 = 13;

pub const COLOR_OK: Rgba = Rgba(0x34, 0xC7, 0x59, 0xFF);
pub const COLOR_WARN: Rgba = Rgba(0xFF, 0x9F, 0x0A, 0xFF);
pub const COLOR_CRIT: Rgba = Rgba(0xFF, 0x45, 0x3A, 0xFF);

pub fn parse_hex_color(hex: &str) -> Option<Rgba> {
    let s = hex.trim().strip_prefix('#').unwrap_or(hex.trim());
    if s.len() != 6 {
        return None;
    }
    let r = u8::from_str_radix(&s[0..2], 16).ok()?;
    let g = u8::from_str_radix(&s[2..4], 16).ok()?;
    let b = u8::from_str_radix(&s[4..6], 16).ok()?;
    Some(Rgba(r, g, b, 0xFF))
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PulseLevel {
    #[default]
    Ok,
    Warn,
    Crit,
}

impl PulseLevel {
    pub fn color(self, fallback: Rgba) -> Rgba {
        match self {
            PulseLevel::Ok => fallback,
            PulseLevel::Warn => COLOR_WARN,
            PulseLevel::Crit => COLOR_CRIT,
        }
    }

    pub fn bar_color(self) -> Rgba {
        match self {
            PulseLevel::Ok => COLOR_OK,
            PulseLevel::Warn => COLOR_WARN,
            PulseLevel::Crit => COLOR_CRIT,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActionKind {
    #[default]
    OpenUrl,
    RunCommand,
    Copy,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct PulseMetric {
    pub label: String,
    pub value: String,
    #[serde(default)]
    pub percent: Option<f32>,
    #[serde(default)]
    pub level: PulseLevel,
    #[serde(default)]
    pub color: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct PulsePill {
    pub label: String,
    pub value: String,
    #[serde(default)]
    pub percent: Option<f32>,
    #[serde(default)]
    pub color: Option<String>,
    #[serde(default)]
    pub level: PulseLevel,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct PulseSection {
    pub title: String,
    #[serde(default)]
    pub metrics: Vec<PulseMetric>,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct PulseAction {
    pub label: String,
    #[serde(default)]
    pub kind: ActionKind,
    pub target: String,
    #[serde(default)]
    pub level: PulseLevel,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct PulseAlert {
    pub id: String,
    #[serde(default)]
    pub level: PulseLevel,
    pub title: String,
    #[serde(default)]
    pub detail: String,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
pub struct PulseReport {
    #[serde(default)]
    pub status: PulseLevel,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub strip_text: Option<String>,
    #[serde(default)]
    pub strip_badge: Option<String>,
    #[serde(default)]
    pub hide_clock: bool,
    #[serde(default)]
    pub strip_pills: Vec<PulsePill>,
    #[serde(default)]
    pub updated_at: Option<String>,
    #[serde(default)]
    pub sections: Vec<PulseSection>,
    #[serde(default)]
    pub actions: Vec<PulseAction>,
    #[serde(default)]
    pub alerts: Vec<PulseAlert>,
}

pub fn pulse_path() -> PathBuf {
    crate::config::config_path()
        .parent()
        .unwrap_or(Path::new("."))
        .join("pulse.json")
}

/// Reads `path` as a `PulseReport`, returning `Default` when missing or invalid.
pub fn load_report(path: &Path) -> PulseReport {
    let Ok(bytes) = std::fs::read(path) else {
        return PulseReport::default();
    };
    serde_json::from_slice(&bytes).unwrap_or_default()
}

/// Emits popups for newly seen alerts and forgets resolved ones so they can
/// notify again if the issue comes back later.
pub fn collect_new_popups(seen: &mut HashSet<String>, report: &PulseReport) -> Vec<PopupKind> {
    let active: HashSet<&str> = report.alerts.iter().map(|a| a.id.as_str()).collect();
    seen.retain(|id| active.contains(id.as_str()));

    let mut out = Vec::new();
    for alert in &report.alerts {
        if seen.insert(alert.id.clone()) {
            let glyph = match alert.level {
                PulseLevel::Crit => '\u{EA39}',
                PulseLevel::Warn => '\u{E7BA}',
                PulseLevel::Ok => '\u{E946}',
            };
            out.push(PopupKind::Note {
                glyph,
                title: alert.title.clone(),
                detail: alert.detail.clone(),
            });
        }
    }
    out
}

/// Executes a quick action from the Pulse panel without blocking the UI thread.
pub fn execute_action(action: &PulseAction) {
    match action.kind {
        ActionKind::OpenUrl => unsafe {
            ShellExecuteW(None, w!("open"), &HSTRING::from(action.target.as_str()), None, None, SW_SHOWNORMAL);
        },
        ActionKind::RunCommand => {
            let _ = Command::new("powershell.exe")
                .args(["-NoProfile", "-WindowStyle", "Hidden", "-Command", &action.target])
                .creation_flags(CREATE_NO_WINDOW.0)
                .spawn();
        }
        ActionKind::Copy => {
            copy_text(&action.target);
        }
    }
}

fn copy_text(text: &str) {
    let wide: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let byte_len = wide.len() * std::mem::size_of::<u16>();
    unsafe {
        if OpenClipboard(None).is_err() {
            return;
        }
        let _ = EmptyClipboard();
        if let Ok(hmem) = GlobalAlloc(GMEM_MOVEABLE, byte_len) {
            let ptr = GlobalLock(hmem) as *mut u16;
            if !ptr.is_null() {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), ptr, wide.len());
                let _ = GlobalUnlock(hmem);
                let _ = SetClipboardData(CF_UNICODETEXT, Some(HANDLE(hmem.0)));
            }
        }
        let _ = CloseClipboard();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_valid_pulse_json_and_falls_back_on_bad_input() {
        let dir = std::env::temp_dir();
        let file = dir.join(format!("pixelperch-pulse-test-{}.json", std::process::id()));
        std::fs::write(
            &file,
            r#"{
                "status": "warn",
                "summary": "WSL RAM 82%",
                "sections": [
                    {
                        "title": "Quotas IA",
                        "metrics": [
                            { "label": "Claude Armand", "value": "OK", "percent": 42.0, "level": "ok" }
                        ]
                    }
                ],
                "actions": [
                    { "label": "Ouvrir T3", "kind": "open_url", "target": "http://127.0.0.1:3780/" }
                ],
                "alerts": [
                    { "id": "wsl-ram", "level": "warn", "title": "WSL RAM", "detail": "36 / 44 GB" }
                ]
            }"#,
        )
        .unwrap();

        let report = load_report(&file);
        assert_eq!(report.status, PulseLevel::Warn);
        assert_eq!(report.sections.len(), 1);
        assert_eq!(report.sections[0].metrics[0].percent, Some(42.0));
        assert_eq!(report.actions[0].kind, ActionKind::OpenUrl);

        std::fs::write(&file, "{broken json").unwrap();
        assert_eq!(load_report(&file), PulseReport::default());
        let _ = std::fs::remove_file(&file);
    }

    #[test]
    fn deduplicates_active_alerts_and_re_emits_after_resolution() {
        let mut seen = HashSet::new();
        let warn_report = PulseReport {
            alerts: vec![PulseAlert {
                id: "t3-down".into(),
                level: PulseLevel::Crit,
                title: "T3 Code WSL down".into(),
                detail: "127.0.0.1:3780 unreachable".into(),
            }],
            ..Default::default()
        };

        assert_eq!(collect_new_popups(&mut seen, &warn_report).len(), 1);
        assert_eq!(collect_new_popups(&mut seen, &warn_report).len(), 0);

        // Alert clears, then comes back.
        assert_eq!(collect_new_popups(&mut seen, &PulseReport::default()).len(), 0);
        assert_eq!(collect_new_popups(&mut seen, &warn_report).len(), 1);
    }
}
