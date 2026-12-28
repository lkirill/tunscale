use super::*;
use ipnet::Ipv4Net;
use std::{
    io::Write,
    process::{Command, Stdio},
};
use vpn_core::TunnelSettings;

pub fn overlaps(a: &Value, b: &Value) -> Vec<Value> {
    fn nets(v: &Value) -> Vec<Ipv4Net> {
        v["routes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|s| s.as_str()?.parse().ok())
            .collect()
    }
    let mut result = vec![];
    let right = nets(b);
    for l in nets(a) {
        for r in &right {
            if l.contains(&r.network()) || r.contains(&l.network()) {
                result.push(json!({"tailscale":l.to_string(),"openvpn":r.to_string(),"kind":if l==*r{"equal"}else{"nested"}}))
            }
        }
    }
    result
}

// A DNS server without a domain would take over unrelated lookups on macOS.
// Keep split routes, report the omission and leave the system resolver untouched.
pub fn omit_unscoped_dns(s: &mut TunnelSettings) -> bool {
    if !s.full_tunnel
        && !s.dns.servers.is_empty()
        && s.dns.match_domains.is_empty()
        && s.dns.search_domains.is_empty()
    {
        s.dns.servers.clear();
        return true;
    }
    false
}

// Restricted to split tunnels. Interface-bound routes disappear with the utun.
pub fn validate(s: &TunnelSettings) -> Result<()> {
    ensure!(
        !s.full_tunnel && s.excluded_routes.is_empty(),
        "only split tunnels supported"
    );
    for r in &s.routes {
        ensure!(
            r.prefix_len() > 1
                && !r.network().is_loopback()
                && !r.contains(&std::net::Ipv4Addr::LOCALHOST),
            "unsafe route"
        );
        if let std::net::IpAddr::V4(g) = s.gateway {
            ensure!(!r.contains(&g), "route includes transport gateway");
        }
    }
    if !s.dns.servers.is_empty() {
        ensure!(
            !s.dns.match_domains.is_empty()
                && s.dns
                    .match_domains
                    .iter()
                    .all(|d| vpn_core::valid_domain(d)),
            "split DNS domains required"
        );
        ensure!(
            s.dns.search_domains.iter().all(|domain| {
                vpn_core::valid_domain(domain)
                    && s.dns.match_domains.iter().any(|zone| {
                        let domain = domain.trim_end_matches('.').to_ascii_lowercase();
                        let zone = zone.trim_end_matches('.').to_ascii_lowercase();
                        domain == zone || domain.ends_with(&format!(".{zone}"))
                    })
            }),
            "search domain outside split DNS scope"
        );
        ensure!(s.dns.servers.iter().all(|ip|matches!(ip,std::net::IpAddr::V4(addr) if s.routes.iter().any(|r|r.contains(addr)))),"DNS outside tunnel routes");
    }
    Ok(())
}
// Keep both settings on the tunnel's service so disconnect removes them together.
fn dns_script(key: &str, dns: &vpn_core::DnsSettings) -> String {
    let addresses = dns
        .servers
        .iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>()
        .join(" ");
    let domains = dns.match_domains.join(" ");
    let mut script = format!(
        "d.init\nd.add ServerAddresses * {addresses}\nd.add SupplementalMatchDomains * {domains}\n"
    );
    // Allow macOS to search matching domains when the lists coincide.
    // Otherwise suppress implicit suffixes and publish only the explicit search list.
    if dns.search_domains != dns.match_domains {
        script.push_str("d.add SupplementalMatchDomainsNoSearch # 1\n");
    }
    if !dns.search_domains.is_empty() {
        script.push_str(&format!(
            "d.add SearchDomains * {}\n",
            dns.search_domains.join(" ")
        ));
    }
    script.push_str(&format!("set {key}\n"));
    script
}

fn scutil(input: &str) -> Result<()> {
    let mut child = Command::new("/usr/sbin/scutil")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    child.stdin.take().unwrap().write_all(input.as_bytes())?;
    let o = child.wait_with_output()?;
    ensure!(
        o.status.success() && o.stderr.is_empty() && o.stdout.is_empty(),
        "scutil failed"
    );
    Ok(())
}
pub struct Lease {
    dns: Option<String>,
    pub tun: vpn_platform::TunInterface,
}
impl Lease {
    pub fn install(tun: vpn_platform::TunInterface, s: &TunnelSettings) -> Result<Self> {
        let mut lease = Self { dns: None, tun };
        let name = &lease.tun.name;
        ensure!(
            name.strip_prefix("utun")
                .is_some_and(|n| n.parse::<u32>().is_ok()),
            "invalid interface"
        );
        for net in &s.routes {
            let result = Command::new("/sbin/route")
                .args(["-n", "add", "-net", &net.to_string(), "-interface", name])
                .output()?;
            ensure!(
                result.status.success() && result.stderr.is_empty(),
                "route unavailable"
            );
        }
        if !s.dns.servers.is_empty() {
            let key = format!("State:/Network/Service/net.tunscale.experimental-{name}/DNS");
            lease.dns = Some(key.clone());
            scutil(&dns_script(&key, &s.dns))?;
        }
        Ok(lease)
    }
}
impl Drop for Lease {
    fn drop(&mut self) {
        if let Some(key) = &self.dns
            && scutil(&format!("remove {key}\n")).is_err()
        {
            eprintln!("DNS cleanup failed for {}", self.tun.name);
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn sample() -> TunnelSettings {
        TunnelSettings {
            address: "10.99.0.10".parse().unwrap(),
            mtu: 1400,
            routes: vec!["10.99.0.0/24".parse().unwrap()],
            excluded_routes: vec![],
            full_tunnel: false,
            gateway: "192.0.2.1".parse().unwrap(),
            dns: vpn_core::DnsSettings {
                servers: vec!["10.99.0.1".parse().unwrap()],
                match_domains: vec!["corp.test".into()],
                search_domains: vec![],
            },
        }
    }
    #[test]
    fn split_only() {
        let mut s = sample();
        assert!(validate(&s).is_ok());
        s.full_tunnel = true;
        assert!(validate(&s).is_err());
        s.full_tunnel = false;
        for net in ["0.0.0.0/0", "128.0.0.0/1", "127.1.0.0/16", "192.0.2.0/24"] {
            s.routes.push(net.parse().unwrap());
            assert!(validate(&s).is_err());
            s.routes.pop();
        }
    }
    #[test]
    fn split_routes_survive_unscoped_dns() {
        let mut s = sample();
        assert!(!omit_unscoped_dns(&mut s));
        s.dns.match_domains.clear();
        let routes = s.routes.clone();
        assert!(omit_unscoped_dns(&mut s));
        assert!(s.dns.servers.is_empty());
        assert_eq!(s.routes, routes);
        assert!(validate(&s).is_ok());
        s.dns.servers.push("10.99.0.1".parse().unwrap());
        s.full_tunnel = true;
        assert!(!omit_unscoped_dns(&mut s));
        assert!(validate(&s).is_err());
    }
    #[test]
    fn dns_scope() {
        let mut s = sample();
        s.dns.match_domains.clear();
        assert!(validate(&s).is_err());
        s.dns.match_domains.push("bad\nname".into());
        assert!(validate(&s).is_err());
        s.dns.match_domains[0] = "lab.test".into();
        s.dns.servers.push("192.0.2.1".parse().unwrap());
        assert!(validate(&s).is_err());
    }
    #[test]
    fn search_domains_follow_openvpn_push() {
        let mut s = sample();
        let key = "State:/Network/Service/test-utun8/DNS";
        let only_match = dns_script(key, &s.dns);
        assert!(only_match.contains("SupplementalMatchDomainsNoSearch # 1"));
        assert!(!only_match.contains("d.add SearchDomains"));
        s.dns.search_domains = s.dns.match_domains.clone();
        assert!(validate(&s).is_ok());
        let search = dns_script(key, &s.dns);
        assert!(search.contains("d.add SupplementalMatchDomains * corp.test\n"));
        assert!(search.contains("d.add SearchDomains * corp.test\n"));
        assert!(!search.contains("NoSearch"));
        assert!(search.ends_with(&format!("set {key}\n")));
        s.dns.match_domains.push("other.test".into());
        let subset = dns_script(key, &s.dns);
        assert!(subset.contains("SupplementalMatchDomainsNoSearch # 1"));
        assert!(subset.contains("d.add SearchDomains * corp.test\n"));
        for bad in ["notcorp.test", "corp.test\nset key", ""] {
            s.dns.search_domains = vec![bad.into()];
            assert!(validate(&s).is_err());
        }
    }

    #[test]
    fn classify() {
        let a = json!({"routes":["10.0.0.0/8","192.168.0.0/16"]});
        let b = json!({"routes":["10.0.0.0/8","10.3.0.0/16","172.16.0.0/12"]});
        let both = overlaps(&a, &b);
        assert_eq!(both.len(), 2);
        assert_eq!(both[0]["kind"], "equal");
        assert_eq!(both[1]["kind"], "nested");
    }
}
