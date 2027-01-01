This beta fixes menu bar icon highlight on macOS 27, derives the Tailscale device name from the Mac's local hostname instead of `tunscale-experimental`, adds standard text-editing shortcuts (`Cmd+C`/`X`/`Z`) in the popover, and polishes the Devices and OpenVPN views.

Tunscale for macOS 14 or later on Apple Silicon. Download the **macOS-arm64.dmg** file and its **.sha256** checksum. From the download directory, run `shasum -a 256 -c Tunscale-v0.1.0-beta.3-macOS-arm64.dmg.sha256` for the downloaded version.

Open the DMG, drag Tunscale to Applications, then eject the disk image. The app uses an ad hoc signature. It has no Developer ID or Apple notarization. A matching checksum checks file integrity but does not prove publisher identity. Review the source and build locally if you prefer. See the README for installation, updates and removal.

Tunscale installs a privileged network service. Disconnect tunnels before upgrading. The VPN engines have not been independently audited. OpenVPN support is limited to split IPv4 configurations.
