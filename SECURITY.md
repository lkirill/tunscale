# Security reports

Use GitHub's private vulnerability reporting under Security if available.
If unavailable, open an issue asking for a private contact without disclosing
technical details. Do not post private keys, profiles, passwords, one-time
codes, device identifiers, internal addresses or unredacted logs.

Report the macOS and Tunscale versions, a minimal reproduction with synthetic
data and the expected and observed behavior. Only the latest beta is maintained.

Tunscale runs a privileged service that can change routes and DNS. Quitting the
menu bar app leaves VPNs running. Remove the service before deleting the app.
Service removal retains local state and Keychain entries.
