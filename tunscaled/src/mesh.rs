use super::*;
use tailscale::tsnet::Server;
use tokio::sync::Notify;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Settings {
    control_url: String,
    hostname: String,
    #[serde(default)]
    accept_routes: bool,
    #[serde(default)]
    accept_dns: bool,
    lab_peer: Option<std::net::Ipv4Addr>,
}

// Never include a control-server response, key or sign-in link in an error.
fn startup_error(err: tailscale::tsnet::Error) -> anyhow::Error {
    use tailscale::tsnet::Error;
    match err {
        Error::Device(reason) => anyhow::anyhow!("Tailscale startup: {reason}"),
        Error::Store(io) => anyhow::anyhow!("Tailscale identity storage: {}", io.kind()),
        Error::State(_) => anyhow::anyhow!("Could not read the saved Tailscale identity."),
        Error::InvalidControlUrl(_) => anyhow::anyhow!("Invalid control server URL."),
        _ => anyhow::anyhow!("Could not start the Tailscale engine."),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Change {
    ExitNode(String),
    TrialExit(String),
    ClearExit,
    AllowLan(bool),
    AcceptDns(bool),
    AcceptRoutes(bool),
}
pub type Update = (Change, tokio::sync::oneshot::Sender<Result<()>>);

async fn apply(device: &tailscale::Device, change: Change) -> Result<()> {
    use tailscale::ExitNodeSelector;
    let result = match change {
        Change::ExitNode(id) | Change::TrialExit(id) => {
            let status = device
                .status()
                .await
                .context("Cannot refresh exit nodes.")?;
            let peer = status
                .peers
                .iter()
                .find(|p| !id.is_empty() && p.stable_id.0 == id && p.is_exit_node)
                .context("This device does not offer an exit route.")?;
            ensure!(
                !peer.expired && peer.online != Some(false),
                "Exit node unavailable."
            );
            device
                .set_exit_node(Some(ExitNodeSelector::StableId(peer.stable_id.clone())))
                .await
        }
        Change::ClearExit => device.set_exit_node(None).await,
        Change::AllowLan(on) => device.set_exit_node_allow_lan_access(on).await,
        Change::AcceptDns(on) => device.set_accept_dns(on).await,
        Change::AcceptRoutes(on) => device.set_accept_routes(on).await,
    };
    result.context("Tailscale could not apply the change. Check DNS and routes.")
}

// Derive a Tailscale device name like the official macOS client: prefer the
// stable macOS LocalHostName (avoiding transient DHCP hostnames), fall back to
// gethostname(3), and sanitize to an RFC 1123 DNS label.
fn sanitize_hostname(raw: &str) -> String {
    let head = raw.trim().split('.').next().unwrap_or("");
    let mut out = String::with_capacity(head.len().min(63));
    let mut prev_dash = false;
    for ch in head.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !out.is_empty() && !prev_dash {
            out.push('-');
            prev_dash = true;
        }
        if out.len() >= 63 {
            break;
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    if out.is_empty() {
        "tunscale".into()
    } else {
        out
    }
}

fn default_hostname() -> String {
    if let Ok(out) = std::process::Command::new("/usr/sbin/scutil")
        .args(["--get", "LocalHostName"])
        .output()
        && out.status.success()
    {
        let name = String::from_utf8_lossy(&out.stdout);
        let sanitized = sanitize_hostname(&name);
        if sanitized != "tunscale" {
            return sanitized;
        }
    }
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc == 0 {
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        return sanitize_hostname(&String::from_utf8_lossy(&buf[..len]));
    }
    "tunscale".into()
}

pub async fn run(
    mode: Mode,
    mut login: Login,
    view: &View,
    cancel: &CancellationToken,
    wake: &Notify,
    mut updates: tokio::sync::mpsc::Receiver<Update>,
) -> Result<()> {
    let cfg: Settings = if matches!(mode, Mode::Service(..)) {
        Settings {
            control_url: login.control.take().context("control URL required")?,
            hostname: default_hostname(),
            accept_routes: login.routes,
            accept_dns: login.dns,
            lab_peer: None,
        }
    } else {
        toml::from_str(&fs::read_to_string("mesh.toml").context("missing mesh.toml")?)
            .context("invalid mesh.toml")?
    };
    let local = cfg
        .control_url
        .strip_prefix("http://127.0.0.1:")
        .is_some_and(|s| s.parse::<u16>().is_ok());
    ensure!(
        cfg.control_url.starts_with("https://") || local,
        "HTTPS required outside loopback"
    );
    ensure!(mode != Mode::Lab || local, "lab requires local Headscale");
    let mut server = Server::new();
    let id = hex::encode(ring::digest::digest(
        &ring::digest::SHA256,
        cfg.control_url.as_bytes(),
    ));
    server.dir = Some(std::env::current_dir()?.join(format!("identity-{id}")));
    server.hostname = Some(cfg.hostname);
    server.control_url = Some(cfg.control_url.clone());
    server.auth_key = login.auth_key.take();
    if mode.native() {
        server.tun = Some(Default::default());
    }
    server.configure(move |c| {
        c.allow_http_key_fetch = local;
        c.accept_dns = cfg.accept_dns;
        c.accept_routes = cfg.accept_routes;
        // Lab must exercise the same runtime feature gate as the app.
        c.network_monitor = true;
        c.disable_port_mapper = true;
    });
    let session = async {
        server.start().await.map_err(startup_error)?;
        let device = server.device().await.context("mesh unavailable")?;
        let mut interval = tokio::time::interval(Duration::from_secs(2));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut deadline = tokio::time::Instant::now();
        let mut testing = false;
        let mut probes = 0u64;
        let mut rebinds = 0u64;
        loop {
            let mut applied = None;
            let mut exit_changed = false;
            tokio::select! {
                biased;
                _ = tokio::time::sleep_until(deadline), if testing => {
                    // Independent of the UI, DNS and the test runner. Close the tunnel
                    // if clearing the temporary selection fails.
                    timeout(Duration::from_secs(6), apply(device, Change::ClearExit))
                        .await.context("Exit trial cleanup timed out.")??;
                    testing = false;
                    exit_changed = true;
                }
                Some((change, reply)) = updates.recv() => {
                    if reply.is_closed() { continue; }
                    exit_changed = matches!(change, Change::ExitNode(_) | Change::TrialExit(_) | Change::ClearExit);
                    let is_trial = matches!(change, Change::TrialExit(_));
                    let clear = matches!(change, Change::ClearExit);
                    if (testing && !clear) || (is_trial && device.exit_node().is_some()) {
                        let _ = reply.send(Err(anyhow::anyhow!("Clear the exit node before changing test settings.")));
                        continue;
                    }
                    if is_trial {
                        deadline = tokio::time::Instant::now() + Duration::from_secs(20);
                        testing = true;
                    }

                    let outcome = tokio::select! {
                        _ = cancel.cancelled() => return Ok(()),
                        r = timeout(Duration::from_secs(6), apply(device, change)) =>
                            r.context("Tailscale settings timed out.").and_then(|r| r),
                    };
                    if (clear && outcome.is_ok()) || (is_trial && outcome.is_err() && device.exit_node().is_none()) {
                        testing = false;
                    }
                    applied = Some((reply, outcome));
                }
                _=wake.notified()=>{
                    if testing {
                        timeout(Duration::from_secs(6), apply(device, Change::ClearExit))
                            .await.context("Exit trial cleanup timed out.")??;
                        testing = false;
                    }
                    device.rebind().await.context("network rebind failed")?;
                    rebinds+=1;
                }
                _=interval.tick()=>(),
            }
            // A slow status read or lab probe must never delay trial cleanup.
            let refresh = async {
                let exit_id = match device.exit_node() {
                    Some(tailscale::ExitNodeSelector::StableId(id)) => Some(id.0),
                    _ => None,
                };
                let mut s = device.status().await.context("mesh status failed")?;
                // The runtime publishes the effective exit asynchronously after set_exit_node.
                // Briefly wait for that snapshot, but never invent an active exit.
                if exit_changed && applied.as_ref().is_none_or(|(_, result)| result.is_ok()) {
                    let settle = async {
                        while s.active_exit_node.as_ref().map(|id| &id.0) != exit_id.as_ref() {
                            tokio::time::sleep(Duration::from_millis(25)).await;
                            let Ok(next) = device.status().await else {
                                break;
                            };
                            s = next;
                        }
                    };
                    let _ = timeout(Duration::from_millis(500), settle).await;
                }
                let peers: Vec<_> = s
                .peers
                .iter()
                .map(|p| {
                    json!({
                        "id":p.stable_id.0, "host":p.host_name, "dns_name":p.display_name,
                        "ip":p.ipv4, "online":p.online, "exit":p.is_exit_node,
                        "rx":p.rx_bytes, "tx":p.tx_bytes, "handshake":p.last_handshake.is_some(),
                        "expired":p.expired, "direct":p.cur_addr.is_some(),
                        "peer_relay":p.peer_relay.is_some(), "relay":p.relay
                    })
                })
                .collect();
                let routes: std::collections::BTreeSet<_> = s
                    .peers
                    .iter()
                    .flat_map(|p| {
                        p.primary_routes
                            .iter()
                            .chain(&p.allowed_routes)
                            .filter(|r| !p.tailscale_ips.contains(&r.addr()) && r.prefix_len() > 0)
                            .map(|r| r.to_string())
                    })
                    .collect();
                if applied.is_none()
                    && mode == Mode::Lab
                    && let Some(ip) = cfg.lab_peer
                    && s.peers.iter().any(|p| p.ipv4 == ip)
                    && device.ping(ip.into(), Duration::from_secs(1)).await.is_ok()
                {
                    probes += 1
                }
                use tailscale::{DeviceState, RegistrationError};
                let live_derps = device.engine_status().await.ok().map(|e| e.live_derps);
                let health = device.health_state();
                let error = match &s.state {
                    DeviceState::Failed(reason) if reason.is_permanent() => bail!(
                        "Tailscale login rejected. Check your auth key or sign in with the browser."
                    ),
                    DeviceState::Failed(RegistrationError::NetworkUnreachable) => {
                        Some("Control server unreachable. Retrying…")
                    }
                    DeviceState::Failed(_) => Some("Waiting for the control server. Retrying…"),
                    DeviceState::NeedsMachineAuth => Some("Waiting for administrator approval."),
                    DeviceState::Expired | DeviceState::NodeRemoved => {
                        bail!("Tailscale needs a new login. Reconnect to sign in.")
                    }
                    _ if health.warnings.contains_key("router") => {
                        Some("macOS could not apply all Tailscale routes.")
                    }
                    _ if health.warnings.contains_key("invalid-packet-filter") => {
                        Some("Invalid Tailscale packet filter.")
                    }
                    _ => None,
                };
                let backend = format!("{:?}", s.backend_state);
                *view.lock().unwrap() = json!({"state":if backend=="Running" {"up"} else {"waiting"},"backend":backend,"error":error,"auth_url":s.state.auth_url().map(|u|u.as_str()),
                "control_url":cfg.control_url,"address":s.self_node.map(|n|n.ipv4),"tun":s.tun,"live_derps":live_derps,"peers":peers,"routes":routes,
                "accept_routes":device.accept_routes(),"magic_dns":s.magic_dns_suffix,"accept_dns":device.accept_dns(),
                "exit_id":exit_id,"active_exit_id":s.active_exit_node.map(|id| id.0),
                "allow_lan":device.exit_node_allow_lan_access(),
                "rebinds":rebinds,"lab_replies":probes});
                Ok::<(), anyhow::Error>(())
            };
            tokio::select! {
                biased;
                _ = tokio::time::sleep_until(deadline), if testing => {
                    // The expired deadline takes priority above on the next iteration.
                    continue;
                }
                result = refresh => result?,
            }
            if let Some((reply, outcome)) = applied {
                let _ = reply.send(outcome);
            }
        }
    };
    let outcome = tokio::select! {_=cancel.cancelled()=>Ok(()),r=session=>r};
    ensure!(
        server.close(Some(Duration::from_secs(5))).await,
        "mesh shutdown timed out"
    );
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitizes_hostnames_to_dns_labels() {
        assert_eq!(sanitize_hostname("MacBook-Pro.local\n"), "macbook-pro");
        assert_eq!(sanitize_hostname("Alex's Mac Studio"), "alex-s-mac-studio");
        assert_eq!(sanitize_hostname("---foo__bar---"), "foo-bar");
        assert_eq!(sanitize_hostname("   "), "tunscale");
        let long = "a".repeat(80);
        assert_eq!(sanitize_hostname(&long).len(), 63);
        let dash_at_boundary = format!("{}-b", "a".repeat(62));
        assert_eq!(sanitize_hostname(&dash_at_boundary), "a".repeat(62));
    }

    #[test]
    fn default_hostname_is_valid_dns_label() {
        let h = default_hostname();
        assert!(!h.is_empty() && h.len() <= 63);
        assert!(h.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'));
        assert!(!h.starts_with('-') && !h.ends_with('-'));
        assert_ne!(h, "tunscale-experimental");
    }
}
