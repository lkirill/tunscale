// Observe payload packets only. Control traffic and keepalives cannot mask a stall.
use serde_json::{Value, json};

#[derive(Default)]
pub struct Channel {
    tx: u64,
    rx: u64,
    first_unanswered: Option<u64>,
    last_sent: Option<u64>,
    last_received: Option<u64>,
    sending_samples: u64,
    stalled: bool,
    renewals: u64,
    last_renewal: Option<u64>,
}
impl Channel {
    pub fn sample(&mut self, now: u64, tx: u64, rx: u64, renewals: u64) -> Value {
        if renewals > self.renewals {
            self.last_renewal = Some(now);
            self.renewals = renewals;
        }
        let received = rx > self.rx;
        if received {
            self.last_received = Some(now);
            self.stalled = false;
        }
        // An isolated burst (or a quiet laptop) is not evidence of packet loss.
        // Once a stall is confirmed, stopping sends is not a recovery signal.
        if received || (!self.stalled && self.last_sent.is_some_and(|t| now - t > 15)) {
            self.first_unanswered = None;
            self.sending_samples = 0;
        }
        if tx > self.tx {
            self.last_sent = Some(now);
            if !received {
                self.first_unanswered.get_or_insert(now);
                self.sending_samples += 1;
            }
        }
        self.tx = tx;
        self.rx = rx;
        let unanswered = self.first_unanswered.map_or(0, |t| now - t);
        self.stalled |= unanswered >= 45 && self.sending_samples >= 6;
        let state = if self.stalled {
            "stalled"
        } else if self.last_received.is_some_and(|t| now - t <= 15) {
            "receiving"
        } else if self.first_unanswered.is_some() {
            "waiting"
        } else {
            "idle"
        };
        json!({"state":state,"uptime":now,"unanswered":unanswered,
            "last_rx":self.last_received.map(|t| now-t),"renewals":renewals,
            "last_renewal":self.last_renewal.map(|t| now-t)})
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn idle_and_short_bursts_are_not_stalls() {
        let mut c = Channel::default();
        assert_eq!(c.sample(90, 0, 0, 0)["state"], "idle");
        assert_eq!(c.sample(91, 500, 0, 0)["state"], "waiting");
        assert_eq!(c.sample(200, 500, 0, 1)["state"], "idle");
        assert_eq!(c.sample(201, 501, 0, 1)["last_renewal"], 1);
    }
    #[test]
    fn renewal_does_not_mask_a_stall_and_payload_clears_it() {
        let mut c = Channel::default();
        for t in 0..45 {
            assert_ne!(c.sample(t, t + 1, 0, 0)["state"], "stalled");
        }
        assert_eq!(c.sample(45, 46, 0, 1)["state"], "stalled");
        assert_eq!(c.sample(90, 46, 0, 1)["state"], "stalled");
        assert_eq!(c.sample(91, 46, 1, 1)["state"], "receiving");
        assert_eq!(c.sample(92, 46, 1, 1)["unanswered"], 0);
    }
}

// A normal OpenVPN ping is one-way. An OCC report can confirm a round trip
// to the gateway but is optional, so silence alone is never a disconnect.
#[derive(Default)]
pub struct GatewayCheck {
    pending: Option<(u64, u64, u64)>,
}

impl GatewayCheck {
    pub fn sample(
        &mut self,
        now: u64,
        stalled: bool,
        stats: &vpn_core::TunnelStats,
    ) -> Option<&'static str> {
        use std::sync::atomic::Ordering::{Acquire, Release};
        if !stalled {
            if self.pending.take().is_some() {
                stats.openvpn_check.store(false, Release);
            }
            return None;
        }
        let sent = stats.openvpn_check_sent.load(Acquire);
        let replies = stats.openvpn_check_replies.load(Acquire);
        let (start, initial_tx, initial_rx) = *self.pending.get_or_insert_with(|| {
            stats.openvpn_check.store(true, Release);
            (now, sent, replies)
        });
        Some(if sent > initial_tx && replies > initial_rx {
            "answered"
        } else if now - start < 8 {
            "checking"
        } else if sent == initial_tx {
            "not_sent"
        } else {
            "unconfirmed"
        })
    }
}

#[cfg(test)]
mod gateway_tests {
    use super::*;
    use std::sync::atomic::Ordering::Relaxed;

    #[test]
    fn one_check_per_stall_and_no_stale_result() {
        let mut check = GatewayCheck::default();
        let stats = vpn_core::TunnelStats::default();
        assert_eq!(check.sample(0, false, &stats), None);
        assert!(!stats.openvpn_check.load(Relaxed));
        assert_eq!(check.sample(45, true, &stats), Some("checking"));
        assert!(stats.openvpn_check.swap(false, Relaxed));
        stats.openvpn_check_sent.store(1, Relaxed);
        assert_eq!(check.sample(53, true, &stats), Some("unconfirmed"));
        assert!(!stats.openvpn_check.load(Relaxed));
        stats.openvpn_check_replies.store(1, Relaxed);
        assert_eq!(check.sample(54, true, &stats), Some("answered"));
        assert_eq!(check.sample(55, false, &stats), None);
        assert_eq!(check.sample(100, true, &stats), Some("checking"));
        assert!(stats.openvpn_check.swap(false, Relaxed));
        assert_eq!(check.sample(108, true, &stats), Some("not_sent"));
    }
}
