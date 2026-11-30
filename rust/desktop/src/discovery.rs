use crate::{network::{Network,PORT},profile::Result};
use mdns_sd::{ServiceDaemon,ServiceEvent,ServiceInfo};
use std::{net::Ipv4Addr,sync::Arc};

const TYPE:&str="_kdeconnect._udp.local.";

fn on_lan(ip:Ipv4Addr)->bool{
    !ip.is_loopback() && !ip.is_multicast() && !ip.is_unspecified() && if_addrs::get_if_addrs().is_ok_and(|ifs|ifs.into_iter().any(|interface| match interface.addr {
        if_addrs::IfAddr::V4(a)=> u32::from(a.ip)&u32::from(a.netmask)==u32::from(ip)&u32::from(a.netmask),
        _=>false
    }))
}

pub async fn browse(net:Arc<Network>)->Result<()>{
    let identity=net.state.lock().unwrap().identity();
    let id=identity["deviceId"].as_str().ok_or("No local ID")?;
    let name=identity["deviceName"].as_str().unwrap_or("Nearo");
    let service=ServiceInfo::new(TYPE,id,&format!("{id}.local."),"",net.port(),&[("id",id),("name",name),("type","desktop"),("protocol","8")][..])?.enable_addr_auto();
    let daemon=ServiceDaemon::new()?;
    daemon.register(service)?;
    let events=daemon.browse(TYPE)?;
    while let Ok(event)=events.recv_async().await{
        let ServiceEvent::ServiceResolved(peer)=event else{continue};
        let peer_id=peer.get_property_val_str("id").unwrap_or_else(||peer.get_fullname().split('.').next().unwrap_or(""));
        if peer_id.is_empty() || peer_id==id || peer_id.len()>128 || !(PORT..=1764).contains(&peer.get_port()){continue;}
        for ip in peer.get_addresses_v4().into_iter().filter(|ip|on_lan(*ip)){
            net.clone().dial(peer_id.to_owned(),(ip,peer.get_port()).into());
            let _=net.announce((ip,PORT).into()).await;
        }
    }
    Ok(())
}
