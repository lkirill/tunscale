// Only Tunscale's already-normalized, inline profiles. No scripts or external file directives.
use super::*;
use std::io::Write;
use std::process::{Command, Stdio};
use vpn_core::OpenVpnProfile;
use zeroize::Zeroizing;
#[derive(Default)]
pub struct Options {
    pub notify_exit: bool,
    pub remote_random: bool,
}
type Material = (
    OpenVpnProfile,
    Option<(String, Zeroizing<Vec<u8>>)>,
    Options,
);

// Keep each entry's original one-based number for diagnostics, even after fallback.
pub fn order_remotes(
    profile: &mut OpenVpnProfile,
    random: bool,
    rng: &mut impl rand::Rng,
) -> Vec<usize> {
    use rand::seq::SliceRandom;
    let mut entries: Vec<_> = (1..).zip(std::mem::take(&mut profile.remotes)).collect();
    if random {
        entries.shuffle(rng);
    }
    let (numbers, remotes) = entries.into_iter().unzip();
    profile.remotes = remotes;
    numbers
}

// Convert local PEM to DER in memory. Never pass private material on argv or write a temporary key.
fn der(data: &str, args: &[&str]) -> Result<Zeroizing<Vec<u8>>> {
    let mut child = Command::new("/usr/bin/openssl")
        .env_clear()
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut input = child.stdin.take().unwrap();
    let result = input.write_all(data.as_bytes());
    drop(input);
    let out = child.wait_with_output()?;
    ensure!(
        result.is_ok() && out.status.success(),
        "Unsupported certificate or encrypted key"
    );
    Ok(Zeroizing::new(out.stdout))
}

pub fn parse(data: &str) -> Result<Material> {
    let mut lines = data.lines();
    let mut cfg = json!({"remotes":[]});
    let mut key = None;
    let mut proto = "udp";
    let mut servers = vec![];
    let mut options = Options::default();
    while let Some(line) = lines.next() {
        if line.is_empty() {
            continue;
        }
        if let Some(tag) = line.strip_prefix('<').and_then(|v| v.strip_suffix('>')) {
            let end = format!("</{tag}>");
            let mut body = Zeroizing::new(String::new());
            loop {
                let l = lines.next().context("Incomplete certificate block")?;
                if l == end {
                    break;
                }
                body.push_str(l);
                body.push('\n');
            }
            match tag {
                "ca" => cfg["ca_pem"] = json!(*body),
                "cert" => {
                    let cert = der(&body, &["x509", "-outform", "DER"])?;
                    cfg["client_certificate"] = json!(hex::encode(ring::digest::digest(
                        &ring::digest::SHA256,
                        &cert
                    )));
                    cfg["client_chain_pem"] = json!(*body);
                }
                "key" => {
                    key = Some(der(
                        &body,
                        &[
                            "pkcs8", "-topk8", "-nocrypt", "-passin", "pass:", "-outform", "DER",
                        ],
                    )?)
                }
                "tls-crypt" | "tls-auth" => {
                    cfg["control_channel"] = json!(tag);
                    cfg["static_key"] = json!(*body);
                }
                _ => bail!("Unsupported inline OpenVPN option"),
            }
            continue;
        }
        let fields: Vec<_> = line.split_whitespace().collect();
        match fields.as_slice() {
            // Userspace only, no packet compression, rustls supports TLS 1.2 and 1.3.
            ["disable-dco"] | ["allow-compression", "no"] | ["tls-version-min", "1.2"] => (),
            // Omnitun owns retry timing. Accept numeric hints without changing the connection budget.
            ["connect-timeout", n] | ["connect-retry", n] if n.parse::<u32>().is_ok() => (),
            ["connect-retry", n, max] if n.parse::<u32>().is_ok() && max.parse::<u32>().is_ok() => {
                ()
            }
            ["remote-random"] => options.remote_random = true,
            ["client" | "tls-client" | "auth-nocache" | "nobind"]
            | ["dev", "tun"]
            | ["remote-cert-tls", "server"] => (),
            ["explicit-exit-notify"] => options.notify_exit = true,
            ["explicit-exit-notify", n] => {
                options.notify_exit = n.parse::<u32>().context("Invalid explicit-exit-notify")? > 0
            }
            ["verb" | "route-metric" | "resolv-retry" | "mute", ..] => (),
            ["static-challenge", ..] => {
                let (message, echo) = line
                    .strip_prefix("static-challenge ")
                    .and_then(|v| v.rsplit_once(' '))
                    .context("Invalid static challenge")?;
                ensure!(matches!(echo, "0" | "1"), "Invalid static challenge");
                let text = if message.starts_with('"') {
                    serde_json::from_str::<String>(message).context("Invalid challenge text")?
                } else {
                    message.to_owned()
                };
                cfg["static_challenge"] = json!({"text": text,"echo":echo=="1"});
            }
            ["auth-user-pass"] => cfg["auth_user_pass"] = json!(true),
            ["proto", p] => proto = p,
            ["remote", host, rest @ ..] if rest.len() <= 2 => {
                servers.push((*host, rest.first().copied(), rest.get(1).copied()))
            }
            ["verify-x509-name", name, "name"] => {
                cfg["verify_x509_name"] = json!({"name":name,"kind":"name"})
            }
            ["reneg-sec", s] => cfg["reneg_sec"] = json!(s.parse::<u32>()?),
            ["cipher" | "data-ciphers", s] => {
                cfg["data_ciphers"] = json!(s.split(':').collect::<Vec<_>>())
            }
            ["auth", s] => cfg["auth_digest"] = json!(s),
            ["key-direction", s] => cfg["key_direction"] = json!(s.parse::<u8>()?),
            [] => continue,
            [name, ..]
                if name.len() <= 48
                    && name
                        .bytes()
                        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-') =>
            {
                bail!("Unsupported OpenVPN option: {name}")
            }
            _ => bail!("Invalid OpenVPN directive"),
        }
    }
    for (host, port, transport) in servers {
        let t = match transport.unwrap_or(proto) {
            "udp" | "udp4" => "udp",
            "tcp" | "tcp4" | "tcp-client" | "tcp4-client" => "tcp",
            _ => bail!("Unsupported transport"),
        };
        cfg["remotes"]
            .as_array_mut()
            .unwrap()
            .push(json!({"host":host,"port":port.unwrap_or("1194").parse::<u16>()?,"transport":t}));
    }
    let profile: OpenVpnProfile = serde_json::from_value(cfg).context("Invalid OpenVPN profile")?;
    profile.validate().context("Unsupported OpenVPN profile")?;
    ensure!(
        profile.client_certificate.is_some() == key.is_some(),
        "Incomplete client certificate"
    );
    let pair = profile.client_certificate.clone().zip(key);
    Ok((profile, pair, options))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exit_notification_is_opt_in() {
        let config = "auth-user-pass\n<ca>\nfixture\n</ca>\nremote one.test 1194\n";
        for (line, expected) in [
            ("", false),
            ("explicit-exit-notify", true),
            ("explicit-exit-notify 0", false),
            ("explicit-exit-notify 2", true),
        ] {
            assert_eq!(
                parse(&format!("{config}{line}")).unwrap().2.notify_exit,
                expected
            );
        }
        assert!(parse(&format!("{config}explicit-exit-notify invalid")).is_err());
    }

    #[test]
    fn remote_random_keeps_original_server_numbers() {
        use rand::SeedableRng;
        let mut rng = rand::rngs::StdRng::seed_from_u64(42);
        let text =
            "auth-user-pass\n<ca>\nfixture\n</ca>\nremote one.test 1194\nremote two.test 1195\n";
        let (mut p, _, opts) = parse(text).unwrap();
        assert!(!opts.remote_random);
        assert_eq!(
            order_remotes(&mut p, opts.remote_random, &mut rng),
            vec![1, 2]
        );
        let mut first = std::collections::BTreeSet::new();
        for _ in 0..16 {
            let (mut p, _, opts) = parse(&format!("{text}remote-random\n")).unwrap();
            assert!(opts.remote_random);
            let order = order_remotes(&mut p, opts.remote_random, &mut rng);
            first.insert(order[0]);
            assert_ne!(order[0], order[1]);
            for (remote, id) in p.remotes.iter().zip(order) {
                assert_eq!(remote.host, ["one.test", "two.test"][id - 1]);
                assert_eq!(remote.port, 1193 + id as u16);
            }
        }
        assert_eq!(first.len(), 2);
    }

    // Opt-in offline check. Read a normalized profile only, never save it or contact a remote.
    #[test]
    #[ignore = "requires TUNSCALE_CHECK_PROFILE"]
    fn check_local_profile() {
        let path = std::env::var_os("TUNSCALE_CHECK_PROFILE").expect("Set TUNSCALE_CHECK_PROFILE");
        let text = Zeroizing::new(std::fs::read_to_string(path).expect("Cannot read profile"));
        assert!(parse(&text).is_ok(), "Profile validation failed");
    }

    #[test]
    fn unsupported_options_report_only_the_directive() {
        for line in [
            "allow-compression yes",
            "tls-version-min 1.3",
            "connect-retry bad",
            "up private-path",
        ] {
            let err = parse(line).err().unwrap().to_string();
            assert_eq!(
                err,
                format!(
                    "Unsupported OpenVPN option: {}",
                    line.split_whitespace().next().unwrap()
                )
            );
        }
    }
}
