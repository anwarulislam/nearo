//! Shared workspace colors, including native Mac controls and the web workspace.
use serde_json::{json, Value};
pub const THEMES: &[(&str, [u32; 4])] = &[
    ("Nearo", [0xffffff, 0x007aff, 0x252527, 0x409cff]),
    ("Codex", [0xfaf9f6, 0x53655f, 0x20211f, 0xa3c5b5]),
    ("Ayu", [0xfaf8f3, 0x9a5a0c, 0x101720, 0xffb454]),
    ("Catppuccin", [0xeff1f5, 0x7354b6, 0x1e1e2e, 0xcba6f7]),
    ("Dracula", [0xf4f0fa, 0x7547a6, 0x282a36, 0xbd93f9]),
    ("Everforest", [0xf4f1df, 0x536c35, 0x2d353b, 0xa7c080]),
    ("GitHub", [0xffffff, 0x0969da, 0x0d1117, 0x58a6ff]),
    ("Gruvbox", [0xfbf1c7, 0x974a11, 0x282828, 0xfabd2f]),
    ("Linear", [0xf6f6fa, 0x5759ae, 0x19191e, 0xa3a2ec]),
    ("Nord", [0xeceff4, 0x426282, 0x2e3440, 0x88c0d0]),
    ("Rose Pine", [0xfaf4ed, 0x925872, 0x191724, 0xebbcba]),
    ("Solarized", [0xfdf6e3, 0x00726e, 0x002b36, 0x2aa198]),
    ("Tokyo Night", [0xe7eaf4, 0x34548a, 0x1a1b26, 0x7aa2f7]),
];

fn mix(a: u32, b: u32, part: f64) -> u32 {
    [16, 8, 0].into_iter().fold(0, |rgb, shift| {
        let start = f64::from((a >> shift) & 255);
        let end = f64::from((b >> shift) & 255);
        rgb | (((start + (end - start) * part).round() as u32) << shift)
    })
}
pub fn palette(seeds: &[u32; 4]) -> Value {
    let mode = |dark: bool| {
        let i = if dark { 2 } else { 0 };
        let (base, accent) = (seeds[i], seeds[i + 1]);
        let shade = |part| mix(base, if dark { 0xffffff } else { 0 }, part);
        let hex = |rgb: u32| format!("#{rgb:06x}");
        json!({"--bg":hex(base),"--side":hex(shade(0.065)),"--toolbar":hex(shade(0.035)),
               "--panel":hex(shade(0.085)),"--field":hex(shade(0.115)),"--panel2":hex(shade(0.115)),
               "--blue":hex(accent),"--blue-bg":hex(mix(accent,0,if dark {0.48} else {0.18}))})
    };
    json!({"light":mode(false),"dark":mode(true)})
}
pub fn palettes() -> Value {
    Value::Object(
        THEMES
            .iter()
            .map(|(name, seeds)| (name.to_string(), palette(seeds)))
            .collect(),
    )
}
