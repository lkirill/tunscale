// Only aggregate IPv4 header observations. Never save addresses or packet data.
use serde_json::{Value, json};
use std::net::Ipv4Addr;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

#[derive(Default)]
pub struct Outbound {
    packets: AtomicU64,
    foreign: AtomicU64,
    malformed: AtomicU64,
    checksum: AtomicU64,
    oversize: AtomicU64,
    fragments: AtomicU64,
    max_size: AtomicU64,
}

impl Outbound {
    pub fn observe(&self, packet: &[u8], assigned: Ipv4Addr, mtu: u16) {
        self.packets.fetch_add(1, Relaxed);
        self.max_size.fetch_max(packet.len() as u64, Relaxed);
        if packet.len() > usize::from(mtu) {
            self.oversize.fetch_add(1, Relaxed);
        }
        let ihl = packet.first().map_or(0, |v| usize::from(v & 15) * 4);
        if ihl < 20
            || ihl > packet.len()
            || packet[0] >> 4 != 4
            || usize::from(u16::from_be_bytes([packet[2], packet[3]])) != packet.len()
        {
            self.malformed.fetch_add(1, Relaxed);
            return;
        }
        if packet[12..16] != assigned.octets() {
            self.foreign.fetch_add(1, Relaxed);
        }
        if packet[6] & 0x3f != 0 || packet[7] != 0 {
            self.fragments.fetch_add(1, Relaxed);
        }
        let sum: u32 = packet[..ihl]
            .chunks_exact(2)
            .map(|w| u32::from(u16::from_be_bytes([w[0], w[1]])))
            .sum();
        if sum % 65535 != 0 {
            self.checksum.fetch_add(1, Relaxed);
        }
    }

    pub fn snapshot(&self) -> Value {
        json!({"packets":self.packets.load(Relaxed), "other_source":self.foreign.load(Relaxed),
               "invalid_length":self.malformed.load(Relaxed), "checksum_mismatch":self.checksum.load(Relaxed),
               "over_mtu":self.oversize.load(Relaxed), "fragments":self.fragments.load(Relaxed),
               "max_size":self.max_size.load(Relaxed)})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ipv4_observations_are_independent() {
        let counts = Outbound::default();
        let mut header = [
            0x45, 0, 0, 20, 0, 0, 0x40, 0, 64, 1, 0x3c, 0xe7, 127, 0, 0, 1, 127, 0, 0, 1,
        ];
        counts.observe(&header, Ipv4Addr::LOCALHOST, 20);
        assert_eq!(counts.snapshot()["checksum_mismatch"], 0);
        header[6] = 0x20;
        counts.observe(&header, Ipv4Addr::UNSPECIFIED, 19);
        for packet in [&header[..0], &header[..19]] {
            counts.observe(packet, Ipv4Addr::LOCALHOST, 20);
        }
        header[3] = 21;
        counts.observe(&header, Ipv4Addr::LOCALHOST, 20);
        assert_eq!(
            counts.snapshot(),
            json!({"packets":5,"other_source":1,"invalid_length":3,"checksum_mismatch":1,"over_mtu":1,"fragments":1,"max_size":20})
        );
    }
}
