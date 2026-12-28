# Tunscale

**Tailscale and OpenVPN in one macOS menu bar app.**

Run both tunnels at once, choose an exit node, inspect overlapping routes
and see which DNS servers handle each domain. The bundled Rust service
**tunscaled** runs both tunnels. No separate VPN executables are required.

**Public beta · Apple Silicon · macOS 14+ · Apache-2.0**

Tunscale is an independent project. The VPN engines have not been independently
audited. OpenVPN currently supports split IPv4 routes and domain-specific DNS.
Test your configuration before depending on it for everyday access.

## Install from a GitHub Release

1. Download the matching `macOS-arm64.dmg` and `.dmg.sha256` files from Releases.
   In the download directory, run the following command with the version you downloaded.

   ```sh
   shasum -a 256 -c Tunscale-v0.1.0-beta.2-macOS-arm64.dmg.sha256
   ```

2. Check for **OK**. A checksum detects file changes but cannot identify the publisher.
   Open the DMG, drag **Tunscale.app** to **Applications**, eject the disk image, then launch Tunscale from Applications.
3. The app is ad hoc signed, without Developer ID or notarization. macOS may
   block the first launch. Only if you have verified and trust this copy, follow
   [Apple’s instructions](https://support.apple.com/en-us/102445) for **Privacy &
   Security → Open Anyway**. If the signature is invalid or macOS reports damage,
   stop and check the download. Keep Gatekeeper enabled.
4. Open Tunscale and choose **Install tunscaled**. Administrator approval installs
   a background service with root privileges to configure tunnels, routes and DNS.
5. Set your control server under **Settings → Tailscale** before signing in,
   or import an OpenVPN profile under **Settings → OpenVPN**.

## Update or remove

Disconnect both tunnels and quit before upgrading. In Applications replace the
entire app, without merging folders. Reopen it and choose **Update or repair**
if prompted. Ad hoc signatures change between builds and may require another
administrator approval. Updating the service interrupts active tunnels.

Before deleting the app, disconnect both VPNs and choose **Settings → VPN
service → Remove tunscaled**. Local state and Keychain entries are retained.

The service reuses existing tunscaled identities by control URL. On first startup it copies eligible OpenVPN configurations for the current account into its private profile directory. It leaves original files and older standalone launchd jobs untouched. Stop using those jobs before connecting. Deleting a copied profile only removes the service copy.

In the home and Settings footers, the stop icon (**Disconnect all**) closes both tunnels. The door icon (**Quit**) leaves them running. Enable **Settings → Tailscale → Connect on launch** to connect once when Tunscale starts using the saved control server, DNS and route settings. It defaults to off. Enable **Launch at login** as well to start Tunscale when you sign in to macOS. Manual disconnects and service restarts do not trigger another attempt. **Settings → VPN Service → Remove tunscaled** unregisters the daemon and retains saved state.

## Connections

Tunscale checks the macOS VPN status of the official Tailscale client at startup and before connecting its own mesh tunnel. When the external tunnel is active or switching, disconnect it in Tailscale to use Tunscale’s Tailscale switch. OpenVPN remains available. Closing Tunscale leaves the external client alone. If both VPNs advertise the same routes, check the selected interfaces in Diagnostics.

If the service starts slowly, the app retries the status request without replaying logins or interrupting existing connections. If you replace the app while it is running, quit and reopen it before updating the service.

- Configure your control server under Tailscale. Exit node selection, LAN access, DNS and subnet preferences can change while connected.
- Use **Settings → Add OpenVPN Config…** to import a profile. Only one OpenVPN profile can connect at a time. Supported configurations use split IPv4 routes and domain-specific DNS. The service validates new profiles before replacing existing files. Certificate-only connections skip the login form. You can save a username and password in Keychain after successful authentication. One-time codes are never saved.
- **Settings → Diagnostics** displays OpenVPN packet counts, the time since the last incoming data and key renewal, system DNS, search domains and routes. If outgoing traffic continues for 45 seconds without incoming data, the home panel offers **Reconnect** for OpenVPN. This may require a new OTP. Keepalives alone do not clear the warning. Overlap warnings compare advertised networks. Actual forwarding depends on macOS routes.

The engines remain unaudited. See [service details and limitations](tunscaled/README.md).

## Development

Run `scripts/check.sh` for the release bundle, a temporary installation test, Swift tests and panel renders in `build/panels`. With the [local test environment](experiments/phase1/README.md) prepared, run `scripts/check.sh --testbed` for Rust tests, simulated macOS routes, local Headscale, DERP and OpenVPN interoperability. These checks do not register the system service or change the Mac's routes.

### Build from source

On an Apple Silicon Mac, install the Xcode command line tools with Swift 6,
Git, Python 3 and stable Rust with Cargo (tested with Rust 1.101.0).
The first build downloads pinned upstream sources and locked Cargo dependencies.

```sh
scripts/build-app.sh
# Optional local installation after reviewing the build
scripts/install-app.sh
```

The app is written to `build/Tunscale.app`. No developer account is required.
To reproduce the release checks and create a DMG and SHA-256 file, run
`scripts/release.sh v0.1.0-beta.2` from the repository root.

### Release process

Public repositories run checks on pull requests and pushes to main using a
standard GitHub-hosted macOS runner. A pushed tag matching the version in
`packaging/Info.plist` (e.g. `v0.1.0-beta.2` or `v0.1.0`) builds and tests
the app, verifies a DMG round trip, and publishes the DMG and checksum.
Beta tags are marked as prereleases. Restrict release tag creation to maintainers.
Private repositories skip both jobs.

## License and reporting

Original code is available under [Apache-2.0](LICENSE). See [NOTICE](NOTICE)
for upstream projects and trademarks. The app bundles dependency notices in
`Contents/Resources/ThirdPartyNotices.txt`. Read [SECURITY.md](SECURITY.md)
before reporting sensitive issues.
