// The test server and disposable preauth key come only from bench.py.
async fn start_mesh() -> anyhow::Result<tailscale::Device> {
    let url = std::env::var("PHASE1_URL")?;
    let port: u16 = url.strip_prefix("http://127.0.0.1:").context("local Headscale required")?.parse()?;
    let key = std::fs::read_to_string(std::env::var("PHASE1_KEYFILE")?)?;
    let mut config = tailscale::Config::default();
    config.control_server_url = format!("http://127.0.0.1:{port}").parse()?;
    config.allow_http_key_fetch = true;
    config.requested_hostname = Some("dual-probe".into());
    config.disable_port_mapper = true;
    config.network_monitor = false;
    config.accept_dns = false;
    let device = tailscale::Device::new(&config, Some(key.trim().to_owned())).await?;
    device.wait_until_running(Some(Duration::from_secs(12))).await?;
    println!("pid {}: mesh registered, userspace", std::process::id());
    Ok(device)
}

async fn check_mesh(device: &tailscale::Device) -> anyhow::Result<()> {
    let peer = std::env::var("MESH_PEER_IP")?.parse()?;
    for _ in 0..10 {
        match device.ping(peer, Duration::from_secs(1)).await {
            Ok(rtt) => {
                println!("pid {}: mesh reply from {peer} in {rtt:?}", std::process::id());
                return tokio::time::timeout(Duration::from_secs(6), async {
                    use tokio::io::{AsyncReadExt, AsyncWriteExt};
                    let mut stream = device.dial_tcp(&format!("{peer}:8443")).await?;
                    for n in 1..=3 {
                        let line = format!("probe-{n}\n");
                        stream.write_all(line.as_bytes()).await?;
                        let expected = format!("reply:{line}");
                        let mut reply = vec![0; expected.len()];
                        stream.read_exact(&mut reply).await?;
                        anyhow::ensure!(reply == expected.as_bytes(), "bad TCP echo");
                        println!("pid {}: TCP echo {n}/3", std::process::id());
                        tokio::time::sleep(Duration::from_millis(500)).await;
                    }
                    Ok(())
                }).await?;
            }
            Err(err) => eprintln!("mesh retry: {err:?}"),
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    bail!("no peer reply during OpenVPN test")
}
