use super::*;
use std::sync::atomic::Ordering;
use tokio::sync::Notify;
use vpn_core::{Engine, ProfileFile, Prompt, Prompter, ProtocolConfig, SessionContext};
use vpn_openvpn::OpenVpnEngine;
use zeroize::Zeroizing;

#[derive(Debug)]
pub struct FreshLogin(pub String);
impl std::fmt::Display for FreshLogin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("fresh login required")
    }
}
impl std::error::Error for FreshLogin {}

#[derive(Default)]
pub struct Prompts(Mutex<Option<tokio::sync::oneshot::Sender<Login>>>);

impl Prompts {
    async fn request(
        &self,
        view: &View,
        name: &str,
        code_only: bool,
        challenge: Option<&str>,
    ) -> Result<Login> {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let id = (u64::from(std::process::id()) << 32) | NEXT.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = tokio::sync::oneshot::channel();
        {
            let mut state = view.lock().unwrap();
            *self.0.lock().unwrap() = Some(tx);
            *state = json!({"state":"waiting","profile":name,"prompt_id":id,
                "code_only":code_only,"challenge":challenge.map(|v|v.chars().take(256).collect::<String>())});
        }
        timeout(Duration::from_secs(120), rx)
            .await
            .context("OpenVPN sign-in expired")?
            .context("Sign-in cancelled")
    }

    pub fn answer(&self, view: &View, id: u64, name: &str, login: Login) -> Result<()> {
        let mut state = view.lock().unwrap();
        ensure!(
            state["prompt_id"] == id && state["profile"] == name,
            "OpenVPN prompt expired"
        );
        if state["code_only"] != true {
            ensure!(
                login.username.as_ref().is_some_and(|s| !s.is_empty())
                    && login.password.as_ref().is_some_and(|s| !s.is_empty()),
                "Login required"
            );
        }
        if !state["challenge"].is_null() {
            ensure!(
                login.otp.as_ref().is_some_and(|s| !s.is_empty()),
                "Code required"
            );
        }
        self.0
            .lock()
            .unwrap()
            .take()
            .context("No prompt")?
            .send(login)
            .map_err(|_| anyhow::anyhow!("OpenVPN prompt expired"))?;
        *state = json!({"state":"connecting","profile":name});
        Ok(())
    }
}

struct Answers {
    interactive: Option<(Arc<Prompts>, View, String)>,
    login: Mutex<Login>,
    key: Option<(String, Zeroizing<Vec<u8>>)>,
}
#[async_trait::async_trait]
impl Prompter for Answers {
    async fn ask(&self, p: Prompt) -> Result<Zeroizing<String>> {
        if let Some(req) = p.sign {
            let (id, key) = self.key.as_ref().context("missing client key")?;
            ensure!(
                id.eq_ignore_ascii_case(&req.certificate),
                "unknown certificate"
            );
            return Ok(Zeroizing::new(sign(&req, key)?));
        }
        if p.key == "otp"
            && let Some((prompts, view, name)) = &self.interactive
        {
            if let Some(code) = self.login.lock().unwrap().otp.take() {
                return Ok(Zeroizing::new(code));
            }
            let mut answer = prompts.request(view, name, true, Some(&p.message)).await?;
            return Ok(Zeroizing::new(answer.otp.take().context("Code required")?));
        }
        let mut l = self.login.lock().unwrap();
        let value = match p.key.as_str() {
            "username" => l.username.clone(),
            "password" => l.password.take(),
            "otp" => l.otp.take(),
            _ => None,
        };
        Ok(Zeroizing::new(value.context("new login required")?))
    }
    async fn open_url(&self, _: &str) -> Result<()> {
        bail!("browser login unavailable")
    }
}
// Adapted from Omnitun openvpn-interop.rs (see OMNITUN-LICENSE).
fn sign(request: &vpn_core::SignRequest, key: &[u8]) -> anyhow::Result<String> {
    use ring::signature::{self, EcdsaKeyPair, RsaKeyPair};
    use vpn_core::SignAlgorithm;
    let data = hex::decode(&request.data)?;
    anyhow::ensure!(
        vpn_core::prompt::is_tls_client_signature_octets(&data),
        "asked to sign something else than a TLS client CertificateVerify"
    );
    let rng = ring::rand::SystemRandom::new();
    let rsa = |padding: &'static dyn signature::RsaEncoding| -> anyhow::Result<Vec<u8>> {
        let pair = RsaKeyPair::from_pkcs8(key).map_err(|e| anyhow::anyhow!("{e}"))?;
        let mut out = vec![0; pair.public().modulus_len()];
        pair.sign(padding, &rng, &data, &mut out)
            .map_err(|e| anyhow::anyhow!("{e}"))?;
        Ok(out)
    };
    let ecdsa = |alg: &'static signature::EcdsaSigningAlgorithm| -> anyhow::Result<Vec<u8>> {
        let pair = EcdsaKeyPair::from_pkcs8(alg, key, &rng).map_err(|e| anyhow::anyhow!("{e}"))?;
        Ok(pair
            .sign(&rng, &data)
            .map_err(|e| anyhow::anyhow!("{e}"))?
            .as_ref()
            .to_vec())
    };
    let signature = match request.algorithm {
        // TLS 1.2 and 1.3 clients do not sign with SHA-1 any more.
        SignAlgorithm::RsaPkcs1Sha1 => bail!("asked for an RSA SHA-1 signature"),
        SignAlgorithm::RsaPkcs1Sha256 => rsa(&signature::RSA_PKCS1_SHA256)?,
        SignAlgorithm::RsaPkcs1Sha384 => rsa(&signature::RSA_PKCS1_SHA384)?,
        SignAlgorithm::RsaPkcs1Sha512 => rsa(&signature::RSA_PKCS1_SHA512)?,
        SignAlgorithm::RsaPssSha256 => rsa(&signature::RSA_PSS_SHA256)?,
        SignAlgorithm::RsaPssSha384 => rsa(&signature::RSA_PSS_SHA384)?,
        SignAlgorithm::RsaPssSha512 => rsa(&signature::RSA_PSS_SHA512)?,
        SignAlgorithm::EcdsaSha256 => ecdsa(&signature::ECDSA_P256_SHA256_ASN1_SIGNING)?,
        SignAlgorithm::EcdsaSha384 => ecdsa(&signature::ECDSA_P384_SHA384_ASN1_SIGNING)?,
    };
    Ok(hex::encode(signature))
}

fn connect_error(error: anyhow::Error) -> anyhow::Error {
    use vpn_core::{FailureKind::*, failure::kind_of};
    // Never pass server-supplied text, credentials, or certificate subjects to the UI.
    let detail = format!("{error:#}").to_ascii_lowercase();
    let message = match kind_of(&error) {
        AuthFailed => "OpenVPN server rejected the login",
        OtpRejected => "OpenVPN server rejected the one-time code",
        _ if detail.contains("cannot resolve") || detail.contains("has no address") => {
            "Cannot resolve the OpenVPN server name"
        }
        _ if detail.contains("no answer from the openvpn server") => {
            "No response from the OpenVPN server"
        }
        _ if detail.contains("cannot sign with") => "OpenVPN client certificate signing failed",
        _ if detail.contains("verify-x509-name") => "OpenVPN server certificate name mismatch",
        _ if detail.contains("unknownissuer") || detail.contains("not issued") => {
            "OpenVPN server certificate issuer mismatch"
        }
        _ if detail.contains("expired") => "OpenVPN certificate expired",
        _ if detail.contains("certificate") => "OpenVPN certificate verification failed",
        _ if detail.contains("cipher") => "OpenVPN cipher negotiation failed",
        _ if detail.contains("compression") => "Unsupported OpenVPN compression",
        _ if detail.contains("tls") => "OpenVPN TLS handshake failed",
        _ if detail.contains("ifconfig") => "OpenVPN server did not assign a valid IPv4 address",
        Timeout => "OpenVPN server did not respond in time",
        Unreachable => "OpenVPN server unreachable or connection closed",
        _ => "OpenVPN session negotiation failed",
    };
    anyhow::anyhow!(message)
}

async fn negotiate(
    engine: &mut OpenVpnEngine,
    ctx: &SessionContext,
    view: &View,
    wake: &Notify,
) -> Result<(vpn_core::TunnelSettings, bool)> {
    // User input has its own deadline. Keep the network timeout at 30s.
    let mut s = {
        let connect = engine.connect(ctx);
        tokio::pin!(connect);
        let mut budget = 30;
        loop {
            tokio::select! {
                result = &mut connect => break result.map_err(connect_error)?,
                _ = wake.notified() => return Err(FreshLogin(ctx.name.clone()).into()),
                _ = tokio::time::sleep(Duration::from_secs(1)) => {
                    if view.lock().unwrap()["state"] != "waiting" { budget -= 1; }
                    ensure!(budget > 0, "OpenVPN server did not respond in time");
                }
            }
        }
    };
    let skipped = network::omit_unscoped_dns(&mut s);
    Ok((s, skipped))
}

pub async fn run(
    mode: Mode,
    profile: Option<String>,
    login: Login,
    view: &View,
    cancel: &CancellationToken,
    wake: &Notify,
    prompts: Arc<Prompts>,
    attempts: AttemptLog,
) -> Result<()> {
    let name = profile.context("profile required")?;
    let (mut p, key, options) = if matches!(mode, Mode::Service(..))
        || (mode == Mode::Lab && name != "lab")
    {
        installed::parse(&profiles::read(&name)?)?
    } else {
        let file: ProfileFile =
            toml::from_str(&fs::read_to_string("profiles.toml").context("missing profiles.toml")?)
                .context("invalid profiles.toml")?;
        let profile = file
            .profiles
            .into_iter()
            .find(|p| p.name == name)
            .context("profile not found")?;
        profile.validate().context("invalid profile")?;
        let ProtocolConfig::OpenVpn(p) = profile.protocol else {
            bail!("expected OpenVPN")
        };
        let key = if let Some(id) = &p.client_certificate {
            ensure!(
                id.len() == 64 && id.bytes().all(|b| b.is_ascii_hexdigit()),
                "invalid certificate fingerprint"
            );
            Some((
                id.clone(),
                Zeroizing::new(
                    fs::read(format!("{}.p8", id.to_ascii_lowercase()))
                        .context("missing PKCS8 key")?,
                ),
            ))
        } else {
            None
        };
        (p, key, installed::Options::default())
    };
    ensure!(p.remote_cert_tls, "server certificate check required");
    if mode == Mode::Lab {
        ensure!(
            p.remotes.iter().all(|r| r.host == "127.0.0.1"),
            "lab requires loopback"
        );
    }
    let interactive = login.interactive;
    let login = if interactive && p.auth_user_pass {
        tokio::select! {
            _ = cancel.cancelled() => return Ok(()),
            _ = wake.notified() => return Err(FreshLogin(name.clone()).into()),
            answer = prompts.request(view, &name, false, p.static_challenge.as_ref().map(|c|c.text.as_str())) => answer?,
        }
    } else {
        login
    };
    if p.auth_user_pass
        && (login.password.is_none() || (p.static_challenge.is_some() && login.otp.is_none()))
    {
        return Err(FreshLogin(name).into());
    }
    let ctx = SessionContext {
        name: name.clone(),
        prompter: Arc::new(Answers {
            interactive: interactive.then(|| (prompts, view.clone(), name.clone())),
            login: Mutex::new(login),
            key,
        }),
        cancel: cancel.child_token(),
        stats: Default::default(),
    };
    let remote_count = p.remotes.len();
    let selected = attempts.lock().unwrap().selected;
    let order = if let Some(number) = selected {
        ensure!(
            (1..=remote_count).contains(&number),
            "Invalid profile server"
        );
        let remote = p.remotes.remove(number - 1);
        p.remotes = vec![remote];
        vec![number]
    } else {
        installed::order_remotes(&mut p, options.remote_random, &mut rand::rng())
    };
    *attempts.lock().unwrap() = Attempts {
        selected,
        order: order.clone(),
        stats: Some(ctx.stats.clone()),
    };
    let mut engine = OpenVpnEngine::new(p);
    let operation = async {
        let (s, dns_skipped) = negotiate(&mut engine, &ctx, view, wake).await?;
        let (mut link, mut lease) = (None, None);
        let io = if mode.native() {
            network::validate(&s)?;
            let (tun, io) = vpn_platform::create(&s, ctx.cancel.clone()).context("utun failed")?;
            lease = Some(network::Lease::install(tun, &s).context("route or DNS setup failed")?);
            io
        } else {
            let (l, io) = lab::Link::new(
                mode == Mode::Lab && std::env::var_os("TUNSCALE_LAB_SEND_ERROR").is_some(),
            );
            link = Some(l);
            io
        };
        let started = std::time::Instant::now();
        let position = ctx.stats.openvpn_remote.load(Ordering::Relaxed) as usize;
        let remote_number = position.checked_sub(1).and_then(|i| order.get(i)).copied();
        let mut check = channel::GatewayCheck::default();
        let outbound = Arc::new(outbound::Outbound::default());
        let observer = outbound.clone();
        let (address, mtu) = (s.address, s.mtu);
        engine.observe_outbound(move |packet| observer.observe(packet, address, mtu));
        let mut health = channel::Channel::default();
        let mut ingress = ingress::Ingress::default();
        let mut count = 0u64;
        let period = if mode == Mode::Lab && std::env::var_os("TUNSCALE_LAB_LOAD").is_some() {
            Duration::from_millis(100)
        } else {
            Duration::from_secs(1)
        };
        let mut tick = tokio::time::interval(period);
        let traffic = engine.run(&ctx, io);
        tokio::pin!(traffic);
        let monitor = async {
            loop {
                tick.tick().await;
                let stats = &ctx.stats;
                let tx = stats.tx_packets.load(Ordering::Relaxed);
                let rx = stats.rx_packets.load(Ordering::Relaxed);
                let send_errors = stats.openvpn_send_errors.load(Ordering::Relaxed);
                let now = started.elapsed().as_secs();
                let channel = health.sample(
                    now,
                    tx + send_errors,
                    rx,
                    stats.openvpn_renewals.load(Ordering::Relaxed),
                );
                let gateway = check.sample(now, channel["state"] == "stalled", stats);
                let writes = lease.as_ref().map(|l| {
                    (
                        l.tun.writes.load(Ordering::Relaxed),
                        l.tun.write_errors.load(Ordering::Relaxed),
                    )
                });
                let incoming = ingress.sample(now, stats, rx, writes);
                *view.lock().unwrap() = json!({"state":"up","profile":name,"address":s.address,"routes":s.routes.iter().map(ToString::to_string).collect::<Vec<_>>(),
                    "full_tunnel":s.full_tunnel,"dns":s.dns,"dns_skipped":dns_skipped,"interface":lease.as_ref().map(|l|&l.tun.name),
                    "remote_number":remote_number,"remote_count":remote_count,
                    "outbound":outbound.snapshot(),"mtu":mtu,
                    "ingress":incoming,
                    "gateway_check":gateway,"send_errors":send_errors,"receive_errors":stats.openvpn_recv_errors.load(Ordering::Relaxed),
                    "channel":channel, "tx":tx, "rx":rx,
                    "keepalives":stats.openvpn_keepalives.load(Ordering::Relaxed),
                    "auth_updates":stats.openvpn_auth_updates.load(Ordering::Relaxed),
                    "drops":stats.openvpn_drops.load(Ordering::Relaxed),"lab_replies":count});
                if mode == Mode::Lab
                    && let Some(l) = link.as_mut()
                    && timeout(Duration::from_millis(900), l.check(s.address))
                        .await
                        .unwrap_or(false)
                {
                    count += 1;
                }
            }
        };
        tokio::select! {
            result=&mut traffic=> match result {
                Err(e) if matches!(vpn_core::failure::kind_of(&e),vpn_core::FailureKind::AuthFailed) => Err(FreshLogin(name.clone()).into()),
                Err(e) if e.to_string().contains("renegotiation") => bail!("OpenVPN key renewal timed out. Reconnect."),
                Err(e) if matches!(vpn_core::failure::kind_of(&e),vpn_core::FailureKind::Unreachable) => bail!("OpenVPN server stopped responding. Reconnect."),
                _ => bail!("OpenVPN session ended. Reconnect."),
            },
            _=monitor=>unreachable!(),
            _=wake.notified()=>Err(FreshLogin(name.clone()).into())
        }
    };
    let result = tokio::select! {_=cancel.cancelled()=>Ok(()),r=operation=>r};
    // The outer select can drop engine.run before its cancellation arm runs.
    // Send at most once while the session and UDP socket still exist.
    if options.notify_exit && cancel.is_cancelled() {
        let _ = timeout(Duration::from_millis(500), engine.notify_exit()).await;
    }
    ctx.cancel.cancel();
    let _ = timeout(Duration::from_secs(3), engine.disconnect()).await;
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn connection_errors_do_not_expose_server_text() {
        let err = vpn_core::failure::failure(vpn_core::FailureKind::AuthFailed, "private reason");
        assert_eq!(
            connect_error(err).to_string(),
            "OpenVPN server rejected the login"
        );
        let err = anyhow::anyhow!("no answer from the OpenVPN server: check tls-auth");
        assert_eq!(
            connect_error(err).to_string(),
            "No response from the OpenVPN server"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore = "explicitly connects to a certificate-only profile without installing routes"]
    async fn check_certificate_connection() -> Result<()> {
        let path =
            std::env::var_os("TUNSCALE_CHECK_PROFILE").context("Set TUNSCALE_CHECK_PROFILE")?;
        let text = Zeroizing::new(fs::read_to_string(path)?);
        let (p, key, _) = installed::parse(&text)?;
        ensure!(
            !p.auth_user_pass && key.is_some() && p.remote_cert_tls,
            "Expected certificate-only profile"
        );
        let ctx = SessionContext {
            name: "check".into(),
            prompter: Arc::new(Answers {
                interactive: None,
                login: Mutex::new(Login::default()),
                key,
            }),
            cancel: CancellationToken::new(),
            stats: Default::default(),
        };
        let mut engine = OpenVpnEngine::new(p);
        let view = Arc::new(Mutex::new(json!({"state":"connecting"})));
        let result = negotiate(&mut engine, &ctx, &view, &Notify::new()).await;
        ctx.cancel.cancel();
        let _ = timeout(Duration::from_secs(3), engine.disconnect()).await;
        let (settings, skipped) = result?;
        eprintln!(
            "Handshake passed. Routes {}, skipped unscoped DNS {}",
            settings.routes.len(),
            skipped
        );
        network::validate(&settings)
    }

    #[tokio::test]
    async fn second_factor_requests_only_a_new_code() {
        let prompts = Arc::new(Prompts::default());
        let view = Arc::new(Mutex::new(json!({"state":"connecting"})));
        let answers = Answers {
            interactive: Some((prompts.clone(), view.clone(), "lab".into())),
            login: Mutex::new(Login::default()),
            key: None,
        };
        let request = tokio::spawn(async move {
            answers
                .ask(Prompt::new("otp", vpn_core::PromptKind::Otp, "Enter code"))
                .await
        });
        timeout(Duration::from_secs(2), async {
            while view.lock().unwrap()["prompt_id"].is_null() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let status = view.lock().unwrap().clone();
        assert_eq!(status["code_only"], true);
        let id = status["prompt_id"].as_u64().unwrap();
        assert!(prompts.answer(&view, id, "lab", Login::default()).is_err());
        let mut login = Login::default();
        login.otp = Some("012345".into());
        prompts.answer(&view, id, "lab", login).unwrap();
        assert_eq!(request.await.unwrap().unwrap().as_str(), "012345");
        assert_eq!(
            *view.lock().unwrap(),
            json!({"state":"connecting","profile":"lab"})
        );
    }
}
