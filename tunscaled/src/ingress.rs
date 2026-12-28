// Aggregate observations only. Never retain frame contents or addresses.
use serde_json::{Value, json};
use std::sync::atomic::Ordering::Relaxed;
use vpn_core::TunnelStats;

#[derive(Default)]
struct Activity {
    count: u64,
    last: Option<u64>,
}

impl Activity {
    fn age(&mut self, now: u64, count: u64) -> Option<u64> {
        if count > self.count {
            self.last = Some(now);
        }
        self.count = count;
        self.last.map(|t| now.saturating_sub(t))
    }
}

#[derive(Default)]
pub struct Ingress {
    wire: Activity,
    keepalive: Activity,
    gateway: Activity,
    written: Activity,
    rx: u64,
    baseline: [u64; 6],
}

impl Ingress {
    // Socket counters include negotiation. Compare changes since the last
    // payload sample, not cumulative wire frames against post-login totals.
    pub fn sample(
        &mut self,
        now: u64,
        stats: &TunnelStats,
        rx: u64,
        tun: Option<(u64, u64)>,
    ) -> Value {
        let wire = stats.openvpn_frames_read.load(Relaxed);
        let bytes = stats.openvpn_frames_read_bytes.load(Relaxed);
        let data = stats.openvpn_data_frames.load(Relaxed);
        let control = stats.openvpn_control_frames.load(Relaxed);
        let ping = stats.openvpn_keepalives.load(Relaxed);
        let occ = stats.openvpn_occ.load(Relaxed);
        let current = [wire, bytes, data, control, ping, occ];
        if self.rx != rx {
            self.baseline = current;
            self.rx = rx;
        }
        let since: [u64; 6] = std::array::from_fn(|i| current[i].saturating_sub(self.baseline[i]));
        let writes = tun.map(|(n, errors)| {
            json!({
                "packets":n, "errors":errors, "last":self.written.age(now,n)
            })
        });
        json!({
            "frames":wire, "last_frame":self.wire.age(now,wire),
            "last_keepalive":self.keepalive.age(now,ping),
            "last_gateway":self.gateway.age(now,stats.openvpn_check_replies.load(Relaxed)),
            "data":data, "control":control, "occ":occ,
            "queued":stats.openvpn_queued.load(Relaxed), "writes":writes,
            "bad_control":stats.openvpn_bad_control.load(Relaxed),
            "malformed":stats.openvpn_bad_frame.load(Relaxed),
            "no_key":stats.openvpn_missing_key.load(Relaxed),
            "open_failed":stats.openvpn_open_failed.load(Relaxed),
            "framing":stats.openvpn_bad_framing.load(Relaxed),
            "since_payload":(rx>0).then(||json!({
                "frames":since[0],"bytes":since[1],"data":since[2],
                "control":since[3],"keepalives":since[4],"occ":since[5]
            }))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn distinguishes_keepalives_from_delivery_and_resets_on_recovery() {
        let stats = TunnelStats::default();
        let mut path = Ingress::default();
        assert!(path.sample(0, &stats, 0, None)["since_payload"].is_null());
        stats.openvpn_frames_read.store(510, Relaxed);
        stats.openvpn_queued.store(501, Relaxed);
        path.sample(112, &stats, 501, Some((500, 1)));
        stats.openvpn_check_replies.store(1, Relaxed);
        path.sample(157, &stats, 501, Some((500, 1)));
        stats.openvpn_frames_read.fetch_add(12, Relaxed);
        stats.openvpn_keepalives.store(11, Relaxed);
        let sample = path.sample(200, &stats, 501, Some((500, 1)));
        assert_eq!(sample["last_gateway"], 43);
        assert_eq!(sample["last_frame"], 0);
        assert_eq!(sample["writes"]["last"], 88);
        assert_eq!(sample["writes"]["errors"], 1);
        assert_eq!(sample["since_payload"]["frames"], 12);
        assert_eq!(sample["since_payload"]["keepalives"], 11);
        let resumed = path.sample(201, &stats, 502, Some((501, 1)));
        assert_eq!(resumed["since_payload"]["frames"], 0);
        assert_eq!(resumed["writes"]["last"], 0);
    }
}
