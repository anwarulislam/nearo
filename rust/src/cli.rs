use base64::{engine::general_purpose::STANDARD, Engine};
use nearo_service::control::{Endpoint, Result};
use serde_json::{json, Value};
use std::env;
use std::fs;
use std::io::{self, IsTerminal, Read, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const USAGE: &str = include_str!("usage.txt");

struct Args(Vec<String>);
impl Args {
    fn option(&mut self, key: &str) -> Result<Option<String>> {
        let Some(index) = self.0.iter().position(|s| s == key) else {
            return Ok(None);
        };
        if self.0.get(index + 1).is_none_or(|s| s.starts_with("--")) {
            return Err(format!("Missing value for {key}").into());
        }
        self.0.remove(index);
        Ok(Some(self.0.remove(index)))
    }
    fn flag(&mut self, key: &str) -> bool {
        self.0.iter().position(|s| s == key).is_some_and(|i| {
            self.0.remove(i);
            true
        })
    }
    fn next(&mut self) -> Result<String> {
        if self.0.is_empty() {
            return Err(USAGE.into());
        }
        Ok(self.0.remove(0))
    }
    fn done(&self) -> Result<()> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(USAGE.into())
        }
    }
}

fn app_executable(path: Option<String>) -> Result<PathBuf> {
    let exe = env::current_exe()?;
    let enclosing = exe
        .ancestors()
        .find(|p| p.extension().is_some_and(|e| e == "app"));
    let local = Path::new(".build/Build/Products/Debug/Nearo.app");
    let app = path
        .map(PathBuf::from)
        .or_else(|| enclosing.map(Path::to_owned))
        .unwrap_or_else(|| {
            if local.is_dir() {
                local.into()
            } else {
                "/Applications/Nearo.app".into()
            }
        });
    let exe = app.join("Contents/MacOS/Nearo");
    let identity = Command::new("/usr/bin/plutil")
        .args(["-extract", "CFBundleIdentifier", "raw"])
        .arg(app.join("Contents/Info.plist"))
        .output()?;
    if !exe.is_file()
        || !identity.status.success()
        || identity.stdout.trim_ascii() != b"com.anwar.Nearo"
        || !app.join("Contents/Helpers/nearo").is_file()
    {
        return Err("Supply a Nearo.app build with the desktop service.".into());
    }
    Ok(exe)
}

fn service(args: &mut Args, profile: &str, endpoint: &Endpoint, json: bool) -> Result<()> {
    let app = args.option("--app")?;
    let verb = args.next()?;
    args.done()?;
    let running = match verb.as_str() {
        "stop" if app.is_none() => {
            endpoint.request(&json!({"action":"stop"}))?;
            let deadline = Instant::now() + Duration::from_secs(60);
            while endpoint.has_owner()? {
                if Instant::now() >= deadline {
                    return Err("Timed out waiting for service shutdown.".into());
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            false
        }
        "run" if profile == "desktop" => {
            return Err(Command::new(app_executable(app)?)
                .arg("--serve")
                .exec()
                .into())
        }
        "start" if profile == "desktop" => {
            let status = json!({"action":"status"});
            if endpoint.request(&status).is_err() {
                let mut child = Command::new(app_executable(app)?)
                    .arg("--serve")
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()?;
                let deadline = Instant::now() + Duration::from_secs(10);
                while endpoint.request(&status).is_err() {
                    if child.try_wait()?.is_some() || Instant::now() >= deadline {
                        return Err("The desktop service did not become ready. Run 'service run' for the startup error.".into());
                    }
                    std::thread::sleep(Duration::from_millis(100));
                }
            }
            true
        }
        _ => return Err(USAGE.into()),
    };
    if json {
        println!("{}", json!({"running":running}));
    } else {
        println!("{}", if running { "Running." } else { "Stopped." });
    }
    Ok(())
}

fn iso_dates(records: &mut Value, key: &str) {
    for record in records.as_array_mut().into_iter().flatten() {
        if let Some(seconds) = record[key].as_f64() {
            let unix = (seconds + 978307200.).floor() as libc::time_t;
            let mut tm = std::mem::MaybeUninit::uninit();
            if unsafe { libc::gmtime_r(&unix, tm.as_mut_ptr()) }.is_null() {
                continue;
            }
            let tm = unsafe { tm.assume_init() };
            record[key] = format!(
                "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
                tm.tm_year + 1900,
                tm.tm_mon + 1,
                tm.tm_mday,
                tm.tm_hour,
                tm.tm_min,
                tm.tm_sec
            )
            .into();
        }
    }
}

fn atomic_write(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let tmp = path.with_file_name(format!(".nearo-preview-{}", std::process::id()));
    let mut file = fs::OpenOptions::new()
        .mode(0o600)
        .write(true)
        .create_new(true)
        .open(&tmp)?;
    let result = file.write_all(bytes).and_then(|_| fs::rename(&tmp, path));
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    Ok(result?)
}

fn widget_status(profile: &str, endpoint: &Endpoint) -> Result<Value> {
    if let Ok((status, _)) = endpoint.request(&json!({"action":"widgetStatus"})) {
        return Ok(status);
    }

    let mut status = json!({"version":1,"devices":[]});
    if profile != "desktop" {
        return Ok(status);
    }
    let root = dirs::data_local_dir()
        .ok_or("No application data directory")?
        .join("Nearo");
    let host = root.join("Host");
    let dir = if host.join("identity.json").try_exists()? {
        host
    } else {
        root.join("desktop")
    };
    let raw = match fs::read(dir.join("preferences.json")) {
        Ok(raw) => raw,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(status),
        Err(error) => return Err(error.into()),
    };
    let prefs: Value = serde_json::from_slice(&raw)?;
    if let Some(paired) = prefs["paired"].as_object() {
        let primary = prefs["selected_device"]
            .as_str()
            .filter(|id| paired.contains_key(*id))
            .or_else(|| paired.keys().next().map(String::as_str));
        if let Some(id) = primary {
            status["primaryDeviceId"] = json!(id);
        }
        status["devices"] = json!(paired
            .iter()
            .map(|(id, trust)| json!({"id":id,"name":trust["name"],"connected":false,"charging":false}))
            .collect::<Vec<_>>());
    }
    Ok(status)
}

fn run() -> Result<()> {
    let mut args = Args(env::args().skip(1).collect());
    if args.0.is_empty() || args.0 == ["--help"] {
        println!("{USAGE}");
        return Ok(());
    }
    let profile = args
        .option("--profile")?
        .unwrap_or_else(|| "desktop".into());
    let endpoint = Endpoint::new(&profile)?;
    let json = args.flag("--json");
    let verb = args.next()?;
    if verb == "widget-status" && json {
        args.done()?;
        println!("{}", widget_status(&profile, &endpoint)?);
        return Ok(());
    }
    if verb == "service" {
        return service(&mut args, &profile, &endpoint, json);
    }
    let device = args.option("--device")?;
    let mut output = None;
    let mut request = json!({"action":verb});
    match verb.as_str() {
        "status" | "devices" | "web" if device.is_none() => {}
        "pair" | "ring" | "clipboard" | "accept" | "decline" | "connect" | "files" | "photos" => {
            request["device"] = device
                .filter(|s| !s.is_empty())
                .ok_or("Supply --device ID.")?
                .into();
            match verb.as_str() {
                "clipboard" => {
                    let mut bytes = Vec::new();
                    io::stdin().take(131073).read_to_end(&mut bytes)?;
                    if bytes.len() > 131072 {
                        return Err("Clipboard text exceeds 128 KiB.".into());
                    }
                    request["text"] = String::from_utf8(bytes)?.into();
                }
                "accept" | "decline" => {
                    request["challenge"] = args
                        .option("--challenge")?
                        .ok_or("Supply --challenge UUID.")?
                        .into();
                }
                "connect" => {
                    request["host"] = args.option("--host")?.ok_or("Supply --host IP.")?.into();
                    request["port"] = args
                        .option("--port")?
                        .ok_or("Supply --port PORT.")?
                        .parse::<u16>()?
                        .into();
                }
                "files" if args.next()? == "list" => {
                    request["action"] = "listFiles".into();
                    if !args.0.is_empty() {
                        request["path"] = args.next()?.into();
                    }
                }
                "photos" if args.next()? == "preview" => {
                    request["action"] = "photoPreview".into();
                    output = args.option("--output")?;
                    if json || (output.is_none() && io::stdout().is_terminal()) {
                        return Err("Use --output FILE or redirect the JPEG to a file.".into());
                    }
                    request["thumbnail"] = args.flag("--thumbnail").into();
                    request["path"] = args.next()?.into();
                }
                "pair" | "ring" => {}
                _ => return Err(USAGE.into()),
            }
        }
        "state" => {
            request = json!({"action":"workspace","device":device,"path":args.option("--thread")?, "section":args.next()?});
        }
        "action" | "setting" | "send-files" => {
            let mut op = json!({"device":device});
            match verb.as_str() {
                "setting" => {
                    op["name"] = "setting".into();
                    op["sim"] = args.option("--sim")?.into();
                    op["id"] = args.next()?.into();
                    op["value"] = args.next()?.into();
                    op["text"] = op["value"].clone();
                }
                "send-files" => {
                    if device.is_none() || args.0.is_empty() {
                        return Err(USAGE.into());
                    }
                    op["name"] = "sendFiles".into();
                    let cwd = env::current_dir()?;
                    op["addresses"] = args
                        .0
                        .drain(..)
                        .map(|p| Value::from(cwd.join(p).to_string_lossy().into_owned()))
                        .collect();
                }
                _ => {
                    op["name"] = args.next()?.into();
                    for key in ["id", "text", "value", "sim"] {
                        op[key] = args.option(&format!("--{key}"))?.into();
                    }
                    let mut addresses = Vec::new();
                    while let Some(s) = args.option("--to")? {
                        addresses.push(s);
                    }
                    if !addresses.is_empty() {
                        op["addresses"] = addresses.into();
                    }
                }
            }
            request = json!({"action":"command","operation":op});
        }
        _ => return Err(USAGE.into()),
    }
    args.done()?;
    let (mut reply, content) = endpoint.request(&request)?;
    if verb == "state" {
        let mut out = io::stdout().lock();
        out.write_all(&content)?;
        out.write_all(b"\n")?;
        return Ok(());
    }
    if json {
        if let Some(records) = reply.get_mut("devices") {
            iso_dates(records, "lastSeen");
        }
        if let Some(records) = reply.get_mut("files") {
            iso_dates(records, "modified");
        }
        let value = match verb.as_str() {
            "devices" => reply.get("devices").cloned().unwrap_or(json!([])),
            "files" => reply.get("files").cloned().unwrap_or(json!([])),
            _ => reply,
        };
        println!("{}", serde_json::to_string_pretty(&value)?);
    } else if let Some(records) = reply["files"].as_array() {
        for f in records {
            println!(
                "{}{}",
                f["path"].as_str().unwrap_or(""),
                if f["directory"] == true { "/" } else { "" }
            );
        }
    } else if let Some(jpeg) = reply["jpeg"].as_str() {
        let bytes = STANDARD.decode(jpeg)?;
        if let Some(path) = output {
            atomic_write(Path::new(&path), &bytes)?;
        } else {
            io::stdout().write_all(&bytes)?;
        }
    } else if let Some(url) = reply["webURL"].as_str() {
        println!("{url}");
    } else {
        if let Some(id) = reply["identity"].as_str() {
            println!("Local device {id} on port {}", reply["port"]);
        }
        if let Some(records) = reply["devices"].as_array() {
            if records.is_empty() {
                println!("No known devices.");
            }
            for d in records {
                println!(
                    "{}\t{}\t{}",
                    d["id"].as_str().unwrap_or(""),
                    d["status"].as_str().unwrap_or(""),
                    d["name"].as_str().unwrap_or("")
                );
            }
        } else {
            println!("Submitted.");
        }
        for c in reply["challenges"].as_array().into_iter().flatten() {
            println!(
                "{} pairing\t{}\tcode {}\tchallenge {}",
                if c["incoming"] == true {
                    "incoming"
                } else {
                    "outgoing"
                },
                c["device"].as_str().unwrap_or(""),
                c["code"].as_str().unwrap_or(""),
                c["id"].as_str().unwrap_or("")
            );
        }
    }
    Ok(())
}

pub(super) fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
