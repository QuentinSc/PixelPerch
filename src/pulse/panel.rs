//! The Pulse tab: renders `data\pulse.json` sections as compact metric cards
//! with progress bars and quick action buttons.

use std::collections::HashSet;
use std::path::PathBuf;

use super::{COLOR_CRIT, COLOR_WARN, PulseLevel, PulseMetric, PulsePill, PulseReport, collect_new_popups, execute_action, load_report, parse_hex_color, pulse_path};
use crate::config::Rgba;
use crate::events::AppEvent;
use crate::layout::RectF;
use crate::panels::{Ctx, Panel, PanelId, StripIndicator};
use crate::popups::PopupKind;
use crate::ui::hit::{Action, HitRegion};
use crate::ui::painter::{Align, Painter, TextStyle};

const GAP: f32 = 8.0;
const PAD: f32 = 12.0;
const RADIUS: f32 = 16.0;
const TILE_ALPHA: u8 = 0x12;
const BAR_TRACK_ALPHA: u8 = 0x22;
const BUTTON_ALPHA: u8 = 0x1C;
const HEAD_H: f32 = 22.0;
const METRIC_ROW_H: f32 = 26.0;
const METRIC_COMPACT_H: f32 = 20.0;
const BAR_H: f32 = 4.0;
const ACTION_BAR_H: f32 = 28.0;

pub struct PulsePanel {
    path: PathBuf,
    report: PulseReport,
    seen_alerts: HashSet<String>,
}

impl Default for PulsePanel {
    fn default() -> Self {
        Self::new()
    }
}

impl PulsePanel {
    pub fn new() -> Self {
        let path = pulse_path();
        let report = load_report(&path);
        Self {
            path,
            report,
            seen_alerts: HashSet::new(),
        }
    }

    fn reload(&mut self) -> bool {
        let next = load_report(&self.path);
        if next == self.report {
            return false;
        }
        self.report = next;
        true
    }
}

fn faint(c: Rgba, a: u8) -> Rgba {
    Rgba(c.0, c.1, c.2, a)
}

fn style(size: f32, weight: u16, color: Rgba) -> TextStyle {
    TextStyle {
        size,
        weight,
        color,
        ..TextStyle::default()
    }
}

fn draw_metric(p: &mut Painter, m: &PulseMetric, r: RectF) {
    let has_bar = m.percent.is_some();
    let text_h = if has_bar { r.h - BAR_H - 4.0 } else { r.h };
    let val_st = TextStyle {
        align: Align::Right,
        ..style(11.5, 600, m.level.color(p.theme.text))
    };
    let val_w = p.text_width(&m.value, &val_st).ceil().min(r.w * 0.52);
    let label_w = (r.w - val_w - 6.0).max(20.0);

    p.text(
        &m.label,
        RectF { x: r.x, y: r.y, w: label_w, h: text_h },
        &style(11.5, 500, p.theme.text),
    );
    p.text(
        &m.value,
        RectF { x: r.x + r.w - val_w, y: r.y, w: val_w, h: text_h },
        &val_st,
    );

    if let Some(pct) = m.percent {
        let frac = (pct / 100.0).clamp(0.0, 1.0);
        let bar_y = r.y + r.h - BAR_H - 2.0;
        let track = RectF { x: r.x, y: bar_y, w: r.w, h: BAR_H };
        p.round_rect(track, BAR_H / 2.0, faint(p.theme.text, BAR_TRACK_ALPHA));
        if frac > 0.0 {
            let bar_col = m.color.as_deref().and_then(parse_hex_color).unwrap_or_else(|| m.level.bar_color());
            let fill = RectF {
                x: r.x,
                y: bar_y,
                w: (r.w * frac).max(BAR_H),
                h: BAR_H,
            };
            p.round_rect(fill, BAR_H / 2.0, bar_col);
        }
    }
}

impl Panel for PulsePanel {
    fn id(&self) -> PanelId {
        PanelId::Pulse
    }

    fn on_open(&mut self, _ctx: &mut Ctx) {
        self.reload();
    }

    fn on_close(&mut self, _ctx: &mut Ctx) {}

    fn draw(&mut self, p: &mut Painter, area: RectF, hits: &mut Vec<HitRegion>) {
        if self.report.sections.is_empty() {
            let msg = if self.report.summary.is_empty() {
                "Pulse: en attente de data\\pulse.json"
            } else {
                &self.report.summary
            };
            p.text(
                msg,
                area,
                &TextStyle {
                    align: Align::Center,
                    ..style(12.5, 500, p.theme.subtext)
                },
            );
            return;
        }

        let has_actions = !self.report.actions.is_empty();
        let grid_h = if has_actions {
            (area.h - ACTION_BAR_H - GAP).max(40.0)
        } else {
            area.h
        };

        let cols = self.report.sections.len().min(3);
        let col_w = (area.w - GAP * (cols.saturating_sub(1) as f32)) / cols as f32;

        for (i, sec) in self.report.sections.iter().take(3).enumerate() {
            let tile = RectF {
                x: area.x + i as f32 * (col_w + GAP),
                y: area.y,
                w: col_w,
                h: grid_h,
            };
            p.round_rect(tile, RADIUS, faint(p.theme.text, TILE_ALPHA));

            let inner_x = tile.x + PAD;
            let inner_w = (tile.w - 2.0 * PAD).max(20.0);
            p.text(
                &sec.title,
                RectF {
                    x: inner_x,
                    y: tile.y + 8.0,
                    w: inner_w,
                    h: HEAD_H,
                },
                &style(12.0, 600, p.theme.subtext),
            );

            let mut y = tile.y + 8.0 + HEAD_H + 4.0;
            let bottom = tile.y + tile.h - 8.0;
            for m in &sec.metrics {
                let row_h = if m.percent.is_some() { METRIC_ROW_H } else { METRIC_COMPACT_H };
                if y + row_h > bottom {
                    break;
                }
                draw_metric(p, m, RectF { x: inner_x, y, w: inner_w, h: row_h });
                y += row_h + 2.0;
            }
        }

        if has_actions {
            let bar_y = area.y + grid_h + GAP;
            let shown = self.report.actions.len().min(5);
            let btn_w = (area.w - GAP * (shown.saturating_sub(1) as f32)) / shown as f32;
            for (idx, act) in self.report.actions.iter().take(shown).enumerate() {
                let r = RectF {
                    x: area.x + idx as f32 * (btn_w + GAP),
                    y: bar_y,
                    w: btn_w,
                    h: ACTION_BAR_H,
                };
                let bg = match act.level {
                    PulseLevel::Crit => faint(COLOR_CRIT, 0x38),
                    PulseLevel::Warn => faint(COLOR_WARN, 0x30),
                    PulseLevel::Ok => faint(p.theme.text, BUTTON_ALPHA),
                };
                p.round_rect(r, ACTION_BAR_H / 2.0, bg);
                p.text(
                    &act.label,
                    r,
                    &TextStyle {
                        align: Align::Center,
                        ..style(11.5, 600, p.theme.text)
                    },
                );
                hits.push(HitRegion {
                    rect: r,
                    action: Action::Pulse(idx),
                    drag: false,
                });
            }
        }
    }

    fn on_action(&mut self, a: &Action, _ctx: &mut Ctx) -> bool {
        let Action::Pulse(idx) = *a else {
            return false;
        };
        if let Some(act) = self.report.actions.get(idx) {
            execute_action(act);
        }
        false
    }

    fn on_event(&mut self, e: &AppEvent, _ctx: &mut Ctx) -> bool {
        if matches!(e, AppEvent::ConfigChanged) {
            return self.reload();
        }
        false
    }

    fn strip_indicator(&self) -> Option<StripIndicator> {
        let color = match self.report.status {
            PulseLevel::Ok => return None,
            PulseLevel::Warn => COLOR_WARN,
            PulseLevel::Crit => COLOR_CRIT,
        };
        let badge = self.report.strip_badge.clone().filter(|s| !s.is_empty());
        let glyph = if self.report.status == PulseLevel::Crit { '\u{EA39}' } else { '\u{E7BA}' };
        Some(StripIndicator { glyph, color, badge })
    }

    fn strip_summary(&self) -> Option<(String, Rgba)> {
        let text = self.report.strip_text.as_ref().filter(|s| !s.is_empty())?;
        let color = match self.report.status {
            PulseLevel::Ok => return Some((text.clone(), Rgba(0x9A, 0x9A, 0x9E, 0xFF))),
            PulseLevel::Warn => COLOR_WARN,
            PulseLevel::Crit => COLOR_CRIT,
        };
        Some((text.clone(), color))
    }

    fn strip_pills(&self) -> Option<(Vec<PulsePill>, bool)> {
        if self.report.strip_pills.is_empty() {
            return None;
        }
        Some((self.report.strip_pills.clone(), self.report.hide_clock))
    }

    fn take_popups(&mut self) -> Vec<PopupKind> {
        collect_new_popups(&mut self.seen_alerts, &self.report)
    }
}
