// Adapted from Omnitun openvpn-interop.rs (see OMNITUN-LICENSE).
use bytes::Bytes;
use std::net::Ipv4Addr;
use tokio::sync::mpsc;
fn checksum(data: &[u8]) -> u16 {
    let mut sum: u32 = data
        .chunks(2)
        .map(|c| u32::from(u16::from_be_bytes([c[0], *c.get(1).unwrap_or(&0)])))
        .sum();
    while sum > 0xffff {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

fn echo_request(src: Ipv4Addr, dst: Ipv4Addr, seq: u16, size: usize) -> Vec<u8> {
    let mut icmp = vec![8, 0, 0, 0, 0x4f, 0x54];
    icmp.extend_from_slice(&seq.to_be_bytes());
    icmp.extend_from_slice(b"omnitun interop");
    icmp.resize(size - 20, 0x5a);
    let sum = checksum(&icmp);
    icmp[2..4].copy_from_slice(&sum.to_be_bytes());
    let mut ip = vec![0x45, 0, 0, 0, 0, 0, 0x40, 0, 64, 1, 0, 0];
    ip[2..4].copy_from_slice(&((20 + icmp.len()) as u16).to_be_bytes());
    ip.extend_from_slice(&src.octets());
    ip.extend_from_slice(&dst.octets());
    let sum = checksum(&ip);
    ip[10..12].copy_from_slice(&sum.to_be_bytes());
    ip.extend_from_slice(&icmp);
    ip
}

/// The sequence number of an echo reply from `from`.
fn echo_reply(packet: &[u8], from: Ipv4Addr) -> Option<u16> {
    let reply =
        packet.len() >= 28 && packet[9] == 1 && packet[12..16] == from.octets() && packet[20] == 0;
    reply.then(|| u16::from_be_bytes([packet[26], packet[27]]))
}

pub struct Link {
    tx: mpsc::Sender<Bytes>,
    rx: mpsc::Receiver<Bytes>,
    seq: u16,
    oversized_once: bool,
    mixed: bool,
}
impl Link {
    pub fn new(oversized_once: bool) -> (Self, vpn_core::PacketIo) {
        let (tx, from_tun) = mpsc::channel(16);
        let (to_tun, rx) = mpsc::channel(16);
        (
            Self {
                tx,
                rx,
                seq: 0,
                oversized_once,
                mixed: std::env::var_os("TUNSCALE_LAB_MIXED").is_some(),
            },
            vpn_core::PacketIo { to_tun, from_tun },
        )
    }
    pub async fn check(&mut self, src: Ipv4Addr) -> bool {
        let dst = Ipv4Addr::new(10, 42, 64, 1);
        self.seq = self.seq.wrapping_add(1);
        let sizes = [43, 84, 511, 1200, 1280, 1351, 1399, 1400];
        let size = if self.mixed {
            sizes[self.seq as usize % sizes.len()]
        } else {
            43
        };
        let mut packet = echo_request(src, dst, self.seq, size);
        if std::mem::take(&mut self.oversized_once) {
            // Loopback only. Force EMSGSIZE locally before UDP can transmit.
            packet.resize(u16::MAX as usize, 0);
            packet[2..4].copy_from_slice(&u16::MAX.to_be_bytes());
            packet[10..12].fill(0);
            let sum = checksum(&packet[..20]);
            packet[10..12].copy_from_slice(&sum.to_be_bytes());
        }
        if self.tx.try_send(packet.into()).is_err() {
            return false;
        }
        while let Some(p) = self.rx.recv().await {
            if echo_reply(&p, dst) == Some(self.seq)
                && p.len() == size
                && p[16..20] == src.octets()
                && checksum(&p[..20]) == 0
                && checksum(&p[20..]) == 0
            {
                return true;
            }
        }
        false
    }
}
