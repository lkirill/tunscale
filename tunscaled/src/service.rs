use super::*;
use std::os::fd::AsRawFd;

unsafe extern "C" {
    fn tunscale_check_client(fd: libc::c_int, pin: *const u8) -> libc::c_int;
}

pub fn trusted(stream: &UnixStream, pin: Option<&[u8; 20]>) -> bool {
    let digest = pin.map_or(std::ptr::null(), |v| v.as_ptr());
    // The verifier borrows the socket and the approved hash only for this call.
    unsafe { tunscale_check_client(stream.as_raw_fd(), digest) == 1 }
}

pub fn console() -> Option<u32> {
    fs::metadata("/dev/console")
        .ok()
        .map(|m| m.uid())
        .filter(|u| *u >= 501)
}

pub fn enter_state(user: u32) -> Result<()> {
    // Preserve identities from previous releases. No keys are copied to the app.
    let dir = format!("/private/var/root/net.tunscale.experimental-{user}");
    fs::create_dir_all(&dir)?;
    let info = fs::symlink_metadata(&dir)?;
    ensure!(
        info.is_dir() && info.uid() == 0 && info.mode() & 0o077 == 0,
        "unsafe state directory"
    );
    std::env::set_current_dir(dir)?;
    Ok(())
}

pub async fn start(mut args: impl Iterator<Item = String>) -> Result<()> {
    ensure!(
        unsafe { libc::geteuid() == 0 && libc::getppid() == 1 },
        "launchd required"
    );
    unsafe {
        libc::umask(0o077);
    }
    let (owner, pin) = match (args.next(), args.next(), args.next()) {
        (Some(user), Some(hash), None) => {
            let uid = user.parse::<u32>()?;
            ensure!(uid >= 501, "invalid service user");
            let mut pin = [0; 20];
            hex::decode_to_slice(hash, &mut pin)?;
            (uid, Some(pin))
        }
        (None, None, None) => {
            // The signed LaunchDaemon is available to the current GUI user only.
            let user = loop {
                if let Some(uid) = console() {
                    break uid;
                }
                tokio::time::sleep(Duration::from_secs(2)).await;
            };
            (user, None)
        }
        _ => bail!("invalid service arguments"),
    };
    enter_state(owner)?;
    serve(Mode::Service(owner, pin), 0).await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn service_lifetime_is_separate_from_vpns() {
        let mut d = Daemon {
            profiles: Default::default(),
            mode: Mode::Service(501, Some([0; 20])),
            mesh: Session::new(),
            vpn: Session::new(),
        };
        assert!(d.handle(Request::Shutdown).await.is_err());
        assert!(!d.handle(Request::Disconnect).await.unwrap());
        assert!(!d.handle(Request::Status).await.unwrap());
        assert_eq!(d.snapshot()["tailscale"]["state"], "down");
        assert_eq!(d.snapshot()["openvpn"]["state"], "down");
    }
}
