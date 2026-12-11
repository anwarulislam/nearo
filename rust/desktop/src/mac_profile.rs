//! Upgrade the shipping Mac profile under the same exclusive lock as a fresh install.
//! Never rewrite the legacy defaults, certificate or key. The migration checkpoint
//! contains only public identity data and the initial preferences.
use crate::profile::{save, Identity, Preferences, Result, Trust};
use plist::Dictionary;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Write,
    path::Path,
    process::{Command, Stdio},
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Device {
    device_id: String,
    device_name: String,
    device_type: String,
    certificate_fingerprint: String,
    paired_date: f64,
    last_seen_date: Option<f64>,
    #[serde(default = "enabled")]
    is_clipboard_sync_enabled: bool,
    #[serde(default = "enabled")]
    is_notification_sync_enabled: bool,
}
fn enabled() -> bool {
    true
}

#[derive(Serialize, Deserialize)]
struct Checkpoint {
    id: String,
    fingerprint: String,
    preferences: Preferences,
}

fn openssl(args: &[&str], input: &[u8]) -> Result<Vec<u8>> {
    let mut child = Command::new("/usr/bin/openssl")
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    child.stdin.take().unwrap().write_all(input)?;
    let result = child.wait_with_output()?;
    if !result.status.success() {
        return Err("Cannot read the existing Nearo TLS identity".into());
    }
    Ok(result.stdout)
}

fn credentials(root: &Path) -> Result<(Vec<u8>, Vec<u8>, String)> {
    let bundle = root.join("identity.p12");
    let (cert, key) = if bundle.try_exists()? {
        let path = bundle.to_str().ok_or("Invalid identity path")?;
        let pass = match fs::read(root.join("identity.pass")) {
            Ok(pass) => pass,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => vec![],
            Err(e) => return Err(e.into()),
        };
        let decode = |password: &[u8]| {
            openssl(
                &["pkcs12", "-in", path, "-passin", "stdin", "-nodes"],
                password,
            )
        };
        let pem = decode(&pass).or_else(|_| decode(b"kdeconnect"))?;
        (
            openssl(&["x509", "-outform", "DER"], &pem)?,
            openssl(&["pkcs8", "-topk8", "-nocrypt", "-outform", "DER"], &pem)?,
        )
    } else {
        let cert = fs::read(root.join("certificate.pem"))?;
        let key = fs::read(root.join("key.pem"))?;
        (
            openssl(&["x509", "-outform", "DER"], &cert)?,
            openssl(&["pkcs8", "-topk8", "-nocrypt", "-outform", "DER"], &key)?,
        )
    };
    let subject = openssl(
        &[
            "x509",
            "-inform",
            "DER",
            "-noout",
            "-subject",
            "-nameopt",
            "sep_multiline",
        ],
        &cert,
    )?;
    let cn = std::str::from_utf8(&subject)?
        .lines()
        .find_map(|l| l.trim().strip_prefix("CN="))
        .unwrap_or("")
        .to_string();
    Ok((cert, key, cn))
}

fn imported_preferences(defaults: &Dictionary) -> Result<Preferences> {
    let string = |key: &str| {
        defaults
            .get(key)
            .and_then(plist::Value::as_string)
            .map(str::to_owned)
    };
    let flag = |key: &str| defaults.get(key).and_then(plist::Value::as_boolean);
    let mut prefs = Preferences {
        away_lock: flag("nearo_lock_when_phone_leaves").unwrap_or(false),
        auto_mount: flag("nearo_files_enabled"),
        copy_codes: flag("nearo_copy_codes_automatically").unwrap_or(false),
        shortcuts: flag("nearo_share_shortcuts").unwrap_or(false),
        pause_calls: flag("nearo_pause_media_during_calls"),
        call_card: flag("nearo_call_card"),
        auto_update: flag("nearo_update_automatic"),
        tailscale: defaults
            .get("nearo_tailscale_discovery")
            .and_then(plist::Value::as_boolean)
            .unwrap_or(true),
        theme: string("workspaceTheme"),
        appearance: string("workspaceAppearance"),
        name: string("nearo_device_name").or_else(|| string("kdeconnect_device_name")),
        reduce_motion: defaults
            .get("nearo_reduce_motion")
            .and_then(plist::Value::as_boolean)
            .unwrap_or(false),
        ..Default::default()
    };
    if let Some(hosts) = defaults
        .get("nearo_host_owners")
        .and_then(plist::Value::as_dictionary)
    {
        prefs.known_hosts.extend(
            hosts
                .keys()
                .filter_map(|host| host.parse::<std::net::Ipv4Addr>().ok())
                .take(128),
        );
    }
    if let Some(ip) = string("nearo_last_peer_ip").and_then(|s| s.parse().ok()) {
        if !prefs.known_hosts.contains(&ip) {
            prefs.known_hosts.push(ip);
        }
    }
    if let Some(manual) = defaults
        .get("nearo_manual_peer_ips")
        .and_then(plist::Value::as_array)
    {
        prefs.known_hosts.extend(
            manual
                .iter()
                .filter_map(|v| v.as_string()?.parse::<std::net::Ipv4Addr>().ok())
                .take(128),
        );
    }
    if let Some(data) = defaults
        .get("nearo_remote_commands")
        .and_then(plist::Value::as_data)
    {
        prefs.commands = serde_json::from_slice(data).unwrap_or_default();
    }
    // A saved empty array is authoritative, including after forgetting the last phone.
    if let Some(raw) = defaults
        .get("nearo_paired_devices")
        .or_else(|| defaults.get("kdeconnect_paired_devices"))
    {
        let devices: Vec<Device> =
            serde_json::from_slice(raw.as_data().ok_or("Unreadable Nearo pair records")?)?;
        for d in devices {
            if d.device_id == "5bbcb3e152d34b9597997d39ca4587ce" {
                continue;
            }
            let fp = d
                .certificate_fingerprint
                .replace(':', "")
                .to_ascii_lowercase();
            if fp.len() != 64
                || !fp.bytes().all(|b| b.is_ascii_hexdigit())
                || d.device_id.is_empty()
            {
                return Err("Invalid saved phone identity or certificate pin".into());
            }
            let cache_id = d.paired_date.to_bits().to_string();
            let old_key = format!("nearo_files_hostkey_{}", d.device_id);
            let ssh_pin = string(&format!("{old_key}_{cache_id}"))
                .or_else(|| string(&old_key))
                .map(|pin| -> Result<String> {
                    use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine};
                    let digest = STANDARD_NO_PAD.decode(
                        pin.strip_prefix("SHA256:")
                            .ok_or("Invalid saved file-server pin")?,
                    )?;
                    if digest.len() != 32 {
                        return Err("Invalid saved file-server pin".into());
                    }
                    Ok(digest.iter().map(|b| format!("{b:02x}")).collect())
                })
                .transpose()?;
            let receive_folder = string(&format!("nearo.receiveFolder.{}", d.device_id))
                .map(std::path::PathBuf::from)
                .filter(|p| p.is_absolute())
                .or_else(dirs::download_dir);
            let use_adb =
                string(&format!("nearo_files_method_{}", d.device_id)).as_deref() == Some("adb");
            let adb =
                string(&format!("nearo_files_adb_{}", d.device_id)).and_then(|s| s.parse().ok());
            prefs.paired.insert(
                d.device_id,
                Trust {
                    fingerprint: fp,
                    name: d.device_name,
                    kind: d.device_type,
                    clipboard: d.is_clipboard_sync_enabled,
                    notifications: d.is_notification_sync_enabled,
                    since: (d.paired_date + 978307200.) as i64,
                    last_seen: d.last_seen_date.map(|t| (t + 978307200.) as i64),
                    cache_id: Some(cache_id),
                    ssh_pin,
                    receive_folder,
                    use_adb,
                    adb,
                },
            );
        }
    }
    Ok(prefs)
}

fn import_history(
    root: &Path,
    dir: &Path,
    settings: &Dictionary,
    prefs: &Preferences,
) -> Result<()> {
    use std::collections::BTreeMap;
    for (id, trust) in &prefs.paired {
        let history = |kind| crate::profile::history_file(dir, id, trust, kind);
        if !history("photos").exists()
            && dirs::data_local_dir().is_some_and(|base| base.join("Nearo") == root)
        {
            if let (Some(base), Some(pairing)) = (dirs::cache_dir(), trust.cache_id.as_deref()) {
                if let Err(err) = crate::photo_cache::import_legacy(
                    &base.join("Nearo/Photos-v2"),
                    &history("photos"),
                    id,
                    pairing,
                ) {
                    eprintln!("Could not import the optional photo cache: {err}");
                }
            }
        }
        let calls = history("calls");
        if !calls.try_exists()? {
            if let Some(mut rows) = settings
                .get(&format!("nearo_call_history_{id}"))
                .and_then(plist::Value::as_data)
                .and_then(|bytes| {
                    serde_json::from_slice::<Vec<nearo_core::calls::Entry>>(bytes).ok()
                })
            {
                rows.truncate(nearo_core::calls::LIMIT);
                for call in &mut rows {
                    call.date += 978307200.;
                }
                save(&calls, &rows)?;
            }
        }
        let contacts = history("contacts");
        let folder_name: String = id
            .chars()
            .filter(|c| c.is_alphanumeric() || *c == '_')
            .collect();
        if contacts.try_exists()? || folder_name.is_empty() {
            continue;
        }
        let folder = root.join("Contacts").join(folder_name);
        let Some(index) = fs::read(folder.join("index.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<BTreeMap<String, i64>>(&bytes).ok())
        else {
            continue;
        };
        let mut cards = BTreeMap::new();
        let mut stamps = BTreeMap::new();
        for (uid, stamp) in index {
            let escaped: String = uid
                .chars()
                .map(|c| {
                    if c.is_alphanumeric() {
                        c.to_string()
                    } else {
                        format!("_{:x}", c as u32)
                    }
                })
                .collect();
            let primary = folder.join(format!("{escaped}.vcf"));
            let text = fs::read_to_string(primary).ok().or_else(|| {
                if Path::new(&uid).file_name()?.to_str()? != uid {
                    return None;
                }
                fs::read_to_string(folder.join(format!("{uid}.vcf"))).ok()
            });
            if let Some(mut card) = text.as_deref().and_then(nearo_core::contacts::vcard) {
                card["id"] = uid.clone().into();
                cards.insert(uid.clone(), card);
                stamps.insert(uid, stamp);
            }
        }
        save(&contacts, &(cards, stamps))?;
    }
    Ok(())
}

fn defaults() -> Result<Dictionary> {
    let result = Command::new("/usr/bin/defaults")
        .args(["export", "com.anwar.Nearo", "-"])
        .output()?;
    if !result.status.success() {
        return Err("Cannot read the existing Nearo preferences".into());
    }
    let value = plist::Value::from_reader(std::io::Cursor::new(result.stdout))?;
    value
        .into_dictionary()
        .ok_or_else(|| "Invalid Mac preference domain".into())
}

pub fn open(root: &Path) -> Result<crate::profile::Profile> {
    let dir = root.join("Host");
    let standalone = root.join("desktop");
    // Older standalone Rust builds already own a complete identity. Prefer the
    // shipping Mac identity when both installations have been used.
    if standalone.join("identity.json").try_exists()?
        && !dir.join("identity.json").try_exists()?
        && !dir.join("mac-upgrade.json").try_exists()?
        && !has_legacy_keys(root)?
        && imported_preferences(&defaults()?)?.paired.is_empty()
    {
        return crate::profile::Profile::open(standalone);
    }
    crate::profile::Profile::open_with(dir.clone(), || upgrade(root, &dir, defaults))
}

fn has_legacy_keys(root: &Path) -> Result<bool> {
    Ok([
        "identity.p12",
        "certificate.pem",
        "key.pem",
        "identity.pass",
    ]
    .iter()
    .map(|name| root.join(name).try_exists())
    .collect::<std::io::Result<Vec<_>>>()?
    .contains(&true))
}

fn upgrade(
    root: &Path,
    dir: &Path,
    defaults: impl FnOnce() -> Result<Dictionary>,
) -> Result<Option<(Identity, Preferences)>> {
    let checkpoint = dir.join("mac-upgrade.json");
    let saved: Option<Checkpoint> = match fs::read(&checkpoint) {
        Ok(data) => Some(serde_json::from_slice(&data)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(e.into()),
    };
    if saved.is_none() && !has_legacy_keys(root)? {
        let prefs = imported_preferences(&defaults()?)?;
        if !prefs.paired.is_empty() {
            return Err(
                "Restore the original Nearo identity to reconnect your paired phones".into(),
            );
        }
        return Ok(None);
    }
    let (cert, key, cn) = credentials(root)?;
    let fingerprint = format!("{:x}", Sha256::digest(&cert));
    let record = if let Some(saved) = saved {
        if saved.fingerprint != fingerprint {
            return Err("The original Mac identity has changed".into());
        }
        saved
    } else {
        let settings = defaults()?;
        let id = settings
            .get("nearo_device_id")
            .or_else(|| settings.get("kdeconnect_device_id"))
            .and_then(plist::Value::as_string)
            .filter(|id| !id.is_empty())
            .unwrap_or(&cn)
            .to_owned();
        if id.is_empty() {
            return Err("Cannot recover the original Mac device ID".into());
        }
        let preferences = imported_preferences(&settings)?;
        import_history(root, dir, &settings, &preferences)?;
        Checkpoint {
            id,
            fingerprint,
            preferences,
        }
    };
    let identity = Identity {
        id: record.id.clone(),
        cert,
        key,
    };
    crate::tls::Config::new(&identity)?;
    let prefs_path = dir.join("preferences.json");
    if !checkpoint.try_exists()? {
        if !prefs_path.try_exists()? {
            save(&prefs_path, &record.preferences)?;
        }
        save(&checkpoint, &record)?;
    } else if !prefs_path.try_exists()? {
        return Err("Restore Nearo's migrated preferences before starting the host".into());
    }
    Ok(Some((identity, record.preferences)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{network::Network, profile::Profile, workspace::Workspace};
    use serde_json::json;
    use std::sync::{Arc, Mutex};
    use tokio::time::{sleep, timeout, Duration};
    use uuid::Uuid;

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn installed_mac_reconnects_without_pairing_or_rewriting_its_identity() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let root = tmp.path();
        let key = root.join("key.pem");
        let cert = root.join("certificate.pem");
        let pkcs = root.join("identity.p12");
        // Match the two OpenSSL steps used by DeviceIdentity in shipping releases.
        fs::write(
            &key,
            openssl(
                &["ecparam", "-name", "prime256v1", "-genkey", "-noout"],
                b"",
            )?,
        )?;
        let result = Command::new("/usr/bin/openssl")
            .args(["req", "-new", "-x509", "-key"])
            .arg(&key)
            .args(["-subj", "/CN=old-mac", "-days", "10", "-out"])
            .arg(&cert)
            .output()?;
        assert!(result.status.success());
        assert!(Command::new("/usr/bin/openssl")
            .args(["pkcs12", "-export", "-inkey"])
            .arg(&key)
            .arg("-in")
            .arg(&cert)
            .arg("-out")
            .arg(&pkcs)
            .args(["-passout", "pass:temporary-test-pass"])
            .output()?
            .status
            .success());
        fs::write(root.join("identity.pass"), b"temporary-test-pass")?;
        let original = fs::read(&pkcs)?;
        fs::remove_file(key)?;
        fs::remove_file(cert)?;
        let mut phone = Profile::open(root.join("phone"))?;
        let phone_id = phone.identity.id.clone();
        let pin = format!("{:X}", Sha256::digest(&phone.identity.cert));
        let colon = pin
            .as_bytes()
            .chunks(2)
            .map(std::str::from_utf8)
            .collect::<std::result::Result<Vec<_>, _>>()?
            .join(":");
        let mut defaults = Dictionary::new();
        defaults.insert("nearo_paired_devices".into(),plist::Value::Data(serde_json::to_vec(&json!([{
            "deviceId":phone_id,"deviceName":"Existing phone","deviceType":"phone","certificateFingerprint":colon,
            "pairedDate":4321.75,"isClipboardSyncEnabled":false,"isNotificationSyncEnabled":false
        }]))?));
        defaults.insert("workspaceTheme".into(), "Nord".into());
        defaults.insert(
            format!("nearo_call_history_{phone_id}"),
            plist::Value::Data(serde_json::to_vec(
                &json!([{"id":"call","date":5.0,"kind":"missed"}]),
            )?),
        );
        let contacts_dir = root.join("Contacts").join(&phone_id);
        fs::create_dir_all(&contacts_dir)?;
        fs::write(contacts_dir.join("index.json"), br#"{"contact/1":22}"#)?;
        fs::write(
            contacts_dir.join("contact_2f1.vcf"),
            "BEGIN:VCARD\nFN:Test Person\nTEL:123\nEND:VCARD",
        )?;
        let dir = root.join("Host");
        let load =
            || Profile::open_with(dir.clone(), || upgrade(root, &dir, || Ok(defaults.clone())));
        let mac = load()?;
        assert_eq!(mac.identity.id, "old-mac");
        let calls: Vec<nearo_core::calls::Entry> = mac.load_history(&phone_id, "calls");
        assert_eq!(calls[0].date, 978307205.);
        let (cards, stamps): (serde_json::Value, serde_json::Value) =
            mac.load_history(&phone_id, "contacts");
        assert_eq!(cards["contact/1"]["name"], "Test Person");
        assert_eq!(stamps["contact/1"], 22);
        assert_eq!(
            mac.prefs.paired[&phone_id].fingerprint,
            pin.to_ascii_lowercase()
        );
        assert!(
            !mac.prefs.paired[&phone_id].clipboard && !mac.prefs.paired[&phone_id].notifications
        );
        assert!(!dir.join("identity.json").exists());
        let original_prefs = fs::read(dir.join("preferences.json"))?;
        let mut probe = Workspace::new(mac);
        let (sender, _receiver) = tokio::sync::mpsc::channel(8);
        let wrong = probe.attach(
            &phone_id,
            Uuid::new_v4(),
            json!({}),
            probe.profile.identity.cert.clone(),
            sender,
            false,
        );
        assert!(wrong
            .unwrap_err()
            .to_string()
            .contains("certificate changed"));
        assert!(probe.live.is_empty());
        drop(probe);
        let mac = load()?;
        let ws = Arc::new(Mutex::new(Workspace::new(mac)));
        let mut trust = ws.lock().unwrap().profile.prefs.paired[&phone_id].clone();
        trust.fingerprint = format!(
            "{:x}",
            Sha256::digest(&ws.lock().unwrap().profile.identity.cert)
        );
        phone.update(|p| {
            p.paired.insert("old-mac".into(), trust);
        })?;
        let other = Arc::new(Mutex::new(Workspace::new(phone)));
        let remote = Network::start(other.clone(), true).await?;
        let host = Network::start(ws.clone(), true).await?;
        host.clone()
            .dial(phone_id.clone(), ([127, 0, 0, 1], remote.port()).into());
        timeout(Duration::from_secs(5), async {
            while ws.lock().unwrap().live.is_empty() || other.lock().unwrap().live.is_empty() {
                sleep(Duration::from_millis(20)).await
            }
        })
        .await?;
        ws.lock()
            .unwrap()
            .action(&json!({"name":"ping","device":phone_id}))?;
        assert!(
            ws.lock().unwrap().challenges().is_empty()
                && other.lock().unwrap().challenges().is_empty()
        );
        assert_eq!(fs::read(pkcs)?, original);
        assert_eq!(fs::read(dir.join("preferences.json"))?, original_prefs);
        // Forgetting a migrated phone must survive a restart, even while the
        // untouched legacy defaults still list that phone as paired.
        let second = root.join("second-install");
        let reopen = || {
            Profile::open_with(second.clone(), || {
                upgrade(root, &second, || Ok(defaults.clone()))
            })
        };
        let mut offline = reopen()?;
        offline.update(|p| {
            p.paired.remove(&phone_id);
        })?;
        drop(offline);
        assert!(reopen()?.prefs.paired.is_empty());
        Ok(())
    }

    #[test]
    fn unreadable_or_missing_identity_never_generates_a_replacement() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path().join("Host");
        let mut defaults = Dictionary::new();
        defaults.insert(
            "nearo_paired_devices".into(),
            plist::Value::Data(b"invalid archive".to_vec()),
        );
        let load = || {
            Profile::open_with(dir.clone(), || {
                upgrade(tmp.path(), &dir, || Ok(defaults.clone()))
            })
        };
        assert!(load().is_err());
        fs::write(tmp.path().join("identity.p12"), b"damaged")?;
        assert!(load().is_err());
        assert!(!dir.join("identity.json").exists());
        assert!(!dir.join("mac-upgrade.json").exists());
        assert_eq!(fs::read(tmp.path().join("identity.p12"))?, b"damaged");
        Ok(())
    }
}
