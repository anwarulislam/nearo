//! A terminal client for the same authenticated loopback API as the desktop window.
use serde_json::{json, Value};
use std::{
    env, fs,
    io::Write,
    process::{Command, Stdio},
};
use url::Url;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
const USAGE: &str = "nearo status | devices | web
nearo state PAGE [--device ID] [--thread ID]
nearo pair|ring --device ID
nearo accept|decline --device ID --challenge UUID
nearo action NAME [--device ID] [--id ID] [--value VALUE] [--text TEXT] [--to NUMBER]
Start nearo-desktop first. For another profile set NEARO_WORKSPACE_URL to its private browser URL.";

fn run() -> Result<()> {
    let mut args = env::args().skip(1);
    let verb = args.next().unwrap_or_else(|| "--help".into());
    if verb == "--help" || verb == "-h" {
        println!("{USAGE}");
        return Ok(());
    }
    let link: String = match env::var("NEARO_WORKSPACE_URL") {
        Ok(url) => url,
        Err(_) => {
            let path = dirs::data_local_dir()
                .ok_or("No local profile")?
                .join("Nearo/desktop/workspace-url.json");
            serde_json::from_slice(&fs::read(path).map_err(|_| "Start nearo-desktop first")?)?
        }
    };
    let mut url = Url::parse(link.trim())?;
    if url.scheme() != "http"
        || url.host_str() != Some("127.0.0.1")
        || url.port().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("Expected a private Nearo loopback link".into());
    }
    let token = url
        .fragment()
        .filter(|s| s.len() == 32 && s.bytes().all(|c| c.is_ascii_hexdigit()))
        .ok_or("Invalid local credential")?
        .to_owned();
    if verb == "web" {
        println!("{url}");
        return Ok(());
    }
    url.set_fragment(None);
    let origin = url.origin().ascii_serialization();
    let mut op = json!({});
    if verb == "state" || verb == "action" {
        op["name"] = args.next().ok_or(USAGE)?.into();
    }
    let mut addresses = Vec::new();
    while let Some(key) = args.next() {
        if key == "--json" {
            continue;
        }
        if ![
            "--id",
            "--device",
            "--text",
            "--value",
            "--thread",
            "--sim",
            "--challenge",
            "--to",
        ]
        .contains(&key.as_str())
        {
            return Err(USAGE.into());
        }
        let val = args.next().ok_or(USAGE)?;
        if key == "--to" {
            addresses.push(val);
        } else {
            op[&key[2..]] = Value::String(val);
        }
    }
    if !addresses.is_empty() {
        op["addresses"] = json!(addresses);
    }
    let data = match verb.as_str() {
        "status" | "devices" => {
            url.set_path(&format!("/api/v1/{verb}"));
            None
        }
        "state" => {
            url.set_path("/api/state");
            let page = op["name"].as_str().unwrap_or("");
            let page = [
                "Overview",
                "Messages",
                "Contacts",
                "Calls",
                "Notifications",
                "Files",
                "Photos",
                "Commands",
                "Settings",
            ]
            .iter()
            .find(|v| v.eq_ignore_ascii_case(page))
            .ok_or("Unknown page")?;
            url.query_pairs_mut()
                .append_pair("page", page)
                .append_pair("device", op["device"].as_str().unwrap_or(""))
                .append_pair("thread", op["thread"].as_str().unwrap_or(""));
            None
        }
        "accept" | "decline" | "pair" | "ring" => {
            url.set_path("/api/v1/command");
            op["action"] = verb.into();
            Some(op)
        }
        "action" => {
            url.set_path("/api/action");
            Some(op)
        }
        _ => return Err(USAGE.into()),
    };
    let mut cmd = Command::new("curl");
    cmd.args([
        "--disable",
        "--noproxy",
        "*",
        "--fail-with-body",
        "--silent",
        "--show-error",
        "--max-time",
        "120",
        "--config",
        "-",
        "--url",
        url.as_str(),
    ]);
    // The private credential and message body travel through stdin.
    let mut config = format!("header = \"Authorization: Bearer {token}\"\n");
    if let Some(body) = data {
        config.push_str(&format!("header = \"Origin: {origin}\"\nheader = \"Content-Type: application/json\"\ndata-binary = {}\n",serde_json::to_string(&serde_json::to_string(&body)?)?));
    }
    let mut child = cmd.stdin(Stdio::piped()).spawn()?;
    child.stdin.take().unwrap().write_all(config.as_bytes())?;
    if !child.wait()?.success() {
        return Err("Local Nearo request failed".into());
    }
    println!();
    Ok(())
}
pub(super) fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
