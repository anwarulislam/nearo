//! A phone can select an ID from the owner's local catalog. Only a local
//! desktop client may edit a command's definition.
use crate::{profile::Result, workspace::Workspace};
use nearo_core::protocol::packet;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::BTreeMap, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    process::Command,
};
use uuid::Uuid;

#[derive(Clone, Serialize, Deserialize, PartialEq)]
pub struct Entry {
    pub id: String,
    pub name: String,
    pub command: String,
}
pub fn configuration<'a>(items: impl Iterator<Item = &'a Entry>) -> Value {
    let map = items
        .map(|v| (&v.id, json!({"name":v.name,"command":v.command})))
        .collect::<BTreeMap<_, _>>();
    json!({"commandList":serde_json::to_string(&map).unwrap_or_default(),"canAddCommand":false})
}
pub fn edit(ws: &mut Workspace, action: &Value) -> Result<()> {
    let mut items = ws.profile.prefs.commands.clone();
    edit_catalog(&mut items, action)?;
    ws.profile.update(|prefs| prefs.commands = items)?;
    publish(ws);
    Ok(())
}

pub(crate) fn edit_catalog(items: &mut Vec<Entry>, action: &Value) -> Result<()> {
    let id = action["id"].as_str().unwrap_or("");
    let index = items.iter().position(|c| c.id == id);
    match action["name"].as_str() {
        Some("saveCommand") => {
            let name = action["text"]
                .as_str()
                .filter(|s| !s.trim().is_empty() && s.len() <= 256)
                .ok_or("Enter a command name")?;
            let command = action["value"]
                .as_str()
                .filter(|s| !s.trim().is_empty() && s.len() <= 32768)
                .ok_or("Enter a command")?;
            let item = Entry {
                id: if id.is_empty() {
                    Uuid::new_v4().to_string()
                } else {
                    id.to_owned()
                },
                name: name.into(),
                command: command.into(),
            };
            if id.is_empty() {
                items.push(item);
            } else {
                items[index.ok_or("Unknown command")?] = item;
            }
        }
        Some("deleteCommand") => {
            items.remove(index.ok_or("Unknown command")?);
        }
        Some("duplicateCommand") => {
            let mut item = items[index.ok_or("Unknown command")?].clone();
            item.name.push_str(" copy");
            item.id = Uuid::new_v4().to_string();
            items.push(item);
        }
        _ => return Err("Unsupported local command operation".into()),
    }
    Ok(())
}

pub(crate) fn publish(ws: &Workspace) {
    let config = configuration(
        ws.profile.prefs.commands.iter().chain(
            ws.shortcut_names
                .iter()
                .filter(|_| ws.profile.prefs.shortcuts),
        ),
    );
    for (id, session) in &ws.live {
        if ws.session_matches(id, session.generation) {
            let _ = session
                .tx
                .try_send(packet("kdeconnect.runcommand", config.clone()));
        }
    }
}

#[cfg(target_os = "macos")]
pub(crate) async fn monitor_shortcuts(state: crate::workspace::Shared) {
    loop {
        let enabled = state.lock().unwrap().profile.prefs.shortcuts;
        let mut list = Vec::new();
        if enabled {
            let task = Command::new("/usr/bin/shortcuts")
                .arg("list")
                .kill_on_drop(true)
                .output();
            if let Ok(Ok(result)) = tokio::time::timeout(Duration::from_secs(10), task).await {
                if result.status.success() {
                    list.extend(
                        String::from_utf8_lossy(&result.stdout)
                            .lines()
                            .filter(|name| !name.is_empty() && name.len() < 1024)
                            .take(4096)
                            .map(|name| Entry {
                                id: format!("shortcut:{name}"),
                                name: name.into(),
                                command: format!("Shortcut: {name}"),
                            }),
                    );
                }
            }
        }
        {
            let mut ws = state.lock().unwrap();
            if ws.shortcut_names != list && ws.profile.prefs.shortcuts == enabled {
                ws.shortcut_names = list;
                publish(&ws);
            }
        }
        tokio::time::sleep(Duration::from_secs(10)).await;
    }
}

async fn capture(input: impl AsyncRead + Unpin) -> Vec<String> {
    let mut bytes = Vec::new();
    let _ = input.take(65536).read_to_end(&mut bytes).await;
    String::from_utf8_lossy(&bytes)
        .lines()
        .take(1024)
        .map(str::to_owned)
        .collect()
}

pub async fn run(
    command: Entry,
    tx: crate::workspace::Sender,
    mut cancel: tokio::sync::oneshot::Receiver<()>,
    execution: u32,
) -> Result<()> {
    if !matches!(
        cancel.try_recv(),
        Err(tokio::sync::oneshot::error::TryRecvError::Empty)
    ) {
        return Ok(());
    }
    #[cfg(windows)]
    let mut process = {
        let mut p = Command::new("cmd.exe");
        p.args(["/D", "/S", "/C", &command.command]);
        p
    };
    #[cfg(unix)]
    let mut process = {
        #[cfg(target_os = "macos")]
        let shortcut = command.id.strip_prefix("shortcut:");
        #[cfg(not(target_os = "macos"))]
        let shortcut: Option<&str> = None;
        if let Some(name) = shortcut {
            let mut p = Command::new("/usr/bin/shortcuts");
            p.args(["run", name]);
            p
        } else {
            let mut p = Command::new("/bin/sh");
            p.args(["-c", &command.command]);
            p
        }
    };
    let mut child = process
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let stdout = child.stdout.take().unwrap();
    let stderr = child.stderr.take().unwrap();
    let update = |body| tx.try_send(packet("kdeconnect.runcommand.output", body));
    update(json!({"commandStarted":true,"command":command.command,"id":execution}))?;
    let result = tokio::select! {
        result=async {tokio::join!(capture(stdout),capture(stderr),child.wait())}=>Some(result),
        _=&mut cancel=>None,
        _=tokio::time::sleep(Duration::from_secs(300))=>None,
    };
    let code = if let Some((stdout, stderr, status)) = result {
        update(json!({"commandOutput":true,"stdout":stdout,"stderr":stderr,"id":execution}))?;
        status?.code().unwrap_or(-1)
    } else {
        let _ = child.kill().await;
        -1
    };
    update(json!({"commandFinished":true,"exitCode":code,"id":execution}))
}
