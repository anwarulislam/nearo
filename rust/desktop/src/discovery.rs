use crate::{
    network::{Network, PORT},
    profile::Result,
};
use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use std::{net::Ipv4Addr, sync::Arc};

const TYPE: &str = "_kdeconnect._udp.local.";

fn on_lan(ip: Ipv4Addr) -> bool {
    !ip.is_loopback()
        && !ip.is_multicast()
        && !ip.is_unspecified()
        && if_addrs::get_if_addrs().is_ok_and(|ifs| {
            ifs.into_iter().any(|interface| match interface.addr {
                if_addrs::IfAddr::V4(a) => {
                    u32::from(a.ip) & u32::from(a.netmask) == u32::from(ip) & u32::from(a.netmask)
                }
                _ => false,
            })
        })
}

pub async fn browse(net: Arc<Network>) -> Result<()> {
    let identity = net.state.lock().unwrap().identity();
    let id = identity["deviceId"].as_str().ok_or("No local ID")?;
    let name = identity["deviceName"].as_str().unwrap_or("Nearo");
    let service = ServiceInfo::new(
        TYPE,
        id,
        &format!("{id}.local."),
        "",
        net.port(),
        &[
            ("id", id),
            ("name", name),
            ("type", "desktop"),
            ("protocol", "8"),
        ][..],
    )?
    .enable_addr_auto();
    let daemon = ServiceDaemon::new()?;
    daemon.register(service)?;
    let events = daemon.browse(TYPE)?;
    while let Ok(event) = events.recv_async().await {
        let ServiceEvent::ServiceResolved(peer) = event else {
            continue;
        };
        let peer_id = peer
            .get_property_val_str("id")
            .unwrap_or_else(|| peer.get_fullname().split('.').next().unwrap_or(""));
        if peer_id.is_empty()
            || peer_id == id
            || peer_id.len() > 128
            || !(PORT..=1764).contains(&peer.get_port())
        {
            continue;
        }
        for ip in peer.get_addresses_v4().into_iter().filter(|ip| on_lan(*ip)) {
            net.clone()
                .dial(peer_id.to_owned(), (ip, peer.get_port()).into());
            let _ = net.announce((ip, PORT).into()).await;
        }
    }
    Ok(())
}

pub async fn tailscale() -> Vec<Ipv4Addr> {
    #[cfg(target_os = "macos")]
    let paths = &[
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ][..];
    #[cfg(windows)]
    let paths = &[r"C:\Program Files\Tailscale\tailscale.exe"][..];
    #[cfg(target_os = "linux")]
    let paths = &["/usr/bin/tailscale", "/usr/local/bin/tailscale"][..];
    let Some(cli) = paths
        .iter()
        .find(|path| std::path::Path::new(path).is_file())
    else {
        return vec![];
    };
    let proc = tokio::process::Command::new(cli)
        .args(["status", "--json"])
        .kill_on_drop(true)
        .output();
    let Ok(Ok(data)) = tokio::time::timeout(std::time::Duration::from_secs(4), proc).await else {
        return vec![];
    };
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&data.stdout) else {
        return vec![];
    };
    let owner = &value["Self"]["UserID"];
    if value["BackendState"] != "Running" || owner.is_null() {
        return vec![];
    }
    value["Peer"]
        .as_object()
        .into_iter()
        .flat_map(|o| o.values())
        .filter(|p| {
            p["UserID"] == *owner
                && p["Online"] == true
                && matches!(p["OS"].as_str(), Some("android" | "iOS" | "ios"))
        })
        .filter_map(|p| {
            p["TailscaleIPs"]
                .as_array()?
                .iter()
                .filter_map(|ip| ip.as_str()?.parse::<Ipv4Addr>().ok())
                .next()
        })
        .take(128)
        .collect()
}
