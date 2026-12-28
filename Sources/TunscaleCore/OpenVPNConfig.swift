import Foundation

/// Turns the user's .ovpn file into one self-contained file for the openvpn that runs as root.
/// Only options known to be harmless pass: others could load code or write files as root.
public enum OpenVPNConfig {
    public struct Invalid: Error, Equatable, LocalizedError {
        let why: String
        init(_ why: String) { self.why = why }
        public var errorDescription: String? { why }
    }

    static let allowed: Set<String> = Set("""
        client tls-client pull pull-filter remote remote-random remote-random-hostname proto port rport lport nobind bind local float \
        dev dev-type topology resolv-retry connect-retry connect-timeout server-poll-timeout explicit-exit-notify \
        keepalive ping ping-restart ping-exit ping-timer-rem inactive \
        route route-ipv6 route-nopull route-metric route-delay route-gateway redirect-gateway redirect-private block-ipv6 allow-recursive-routing \
        dhcp-option dns cipher data-ciphers data-ciphers-fallback ncp-ciphers auth auth-nocache auth-user-pass static-challenge \
        remote-cert-tls remote-cert-ku remote-cert-eku ns-cert-type verify-x509-name verify-hash peer-fingerprint \
        tls-version-min tls-version-max tls-cipher tls-ciphersuites tls-groups tls-cert-profile tls-timeout hand-window tran-window key-direction \
        reneg-sec reneg-bytes reneg-pkts comp-lzo compress allow-compression comp-noadapt \
        tun-mtu mssfix fragment link-mtu mtu-disc sndbuf rcvbuf socket-flags txqueuelen fast-io \
        verb mute mute-replay-warnings replay-window push-peer-info ignore-unknown-option disable-dco disable-occ \
        http-proxy http-proxy-retry http-proxy-option socks-proxy socks-proxy-retry
        """.split(separator: " ").map(String.init))

    /// Left out without a word: Tunscale does this itself, or it has no meaning on a Mac.
    static let dropped: Set<String> = Set("""
        up down up-delay up-restart down-pre route-up route-pre-down script-security setenv setenv-safe dns-updown \
        persist-tun persist-key user group log log-append status status-version writepid daemon syslog suppress-timestamps nice \
        auth-retry askpass connect-retry-max management management-hold management-query-passwords \
        block-outside-dns register-dns ip-win32 win-sys route-method tap-sleep dhcp-renew dhcp-release windows-driver
        """.split(separator: " ").map(String.init))

    /// Options that name a file, which is copied into the result.
    static let files: Set<String> = ["ca", "cert", "key", "extra-certs", "tls-auth", "tls-crypt", "tls-crypt-v2", "crl-verify", "pkcs12"]

    /// "My Office.ovpn" becomes my-office, or my-office-2 if that is taken.
    public static func id(for url: URL, taken: [String]) -> String {
        let latin = url.deletingPathExtension().lastPathComponent.applyingTransform(StringTransform("Any-Latin; Latin-ASCII; Lower"), reverse: false) ?? ""
        let words = latin.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        let base = words.isEmpty ? "vpn" : String(words.prefix(28)).trimmingCharacters(in: ["-"])
        return ([base] + (2...).lazy.prefix(98).map { "\(base)-\($0)" }).first { !taken.contains($0) } ?? base
    }

    public static func prepare(_ url: URL) throws -> String {
        let folder = url.deletingLastPathComponent()
        return try prepare(text(of: url)) { name in
            try Data(contentsOf: name.hasPrefix("/") ? URL(fileURLWithPath: name) : folder.appending(path: name))
        }
    }

    private static func text(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard data.count < 1 << 20, let text = String(data: data, encoding: .utf8) else { throw Invalid("This is not an OpenVPN configuration.") }
        return text
    }

    static func prepare(_ text: String, read: (String) throws -> Data) throws -> String {
        var out: [String] = [], names: Set<String> = []
        try convert(text, into: &out, names: &names, inConnection: false, read: read)
        guard names.contains("remote") else { throw Invalid("The configuration names no server (remote).") }
        guard names.contains("client") || names.contains("tls-client") else { throw Invalid("This is not a client configuration.") }
        // A fixed local port would clash when switching from one VPN to another.
        if names.isDisjoint(with: ["nobind", "bind", "local", "lport", "port"]) { out.append("nobind") }
        return out.joined(separator: "\n") + "\n"
    }

    private static func convert(_ text: String, into out: inout [String], names: inout Set<String>, inConnection: Bool,
                                read: (String) throws -> Data) throws {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }[...]
        if let first = lines.first, first.hasPrefix("\u{FEFF}") { lines[lines.startIndex] = String(first.dropFirst()) }
        while let line = lines.popFirst() {
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("<"), line.hasSuffix(">") {
                let tag = String(line.dropFirst().dropLast()), close = "</\(tag)>"
                guard let end = lines.firstIndex(where: { $0.hasPrefix(close) }) else { throw Invalid("<\(tag)> is not closed.") }
                let body = Array(lines[..<end])
                lines = lines[(end + 1)...]
                switch tag {
                case "connection" where !inConnection:
                    var inner: [String] = []
                    try convert(body.joined(separator: "\n"), into: &inner, names: &names, inConnection: true, read: read)
                    out += ["<connection>"] + inner + [close]
                case "auth-user-pass": out.append("auth-user-pass")   // always asked, never stored
                case _ where files.contains(tag) || tag == "peer-fingerprint": out += block(tag, body)
                default: throw Invalid("The configuration uses <\(tag)>, which Tunscale does not support.")
                }
                names.insert(tag)
                continue
            }
            // openvpn reads 256 bytes at a time, so the tail of a longer line would count as a new one.
            guard line.utf8.count < 250, !line.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\t" }) else {
                throw Invalid("The configuration has a line that is too long or has control characters.")
            }
            var words = try words(line)
            var name = words.removeFirst()
            if name.hasPrefix("--") { name = String(name.dropFirst(2)) }
            names.insert(name)
            if dropped.contains(name) { continue }
            if files.contains(name) {
                guard let file = words.first else { throw Invalid("\(name) names no file.") }
                if file != "[inline]" { out += block(name, try contents(of: file, for: name, read: read)) }
                if name == "tls-auth", words.count > 1, ["0", "1"].contains(words[1]) { out.append("key-direction \(words[1])") }
                continue
            }
            guard allowed.contains(name) else { throw Invalid("The configuration uses “\(name)”, which Tunscale does not support.") }
            switch name {
            case "auth-user-pass": out.append(name); continue
            case "dev", "dev-type":
                guard words.first?.hasPrefix("tun") == true else { throw Invalid("Only “dev tun” configurations are supported.") }
                out.append("\(name) tun"); continue
            // A third word would name a file for openvpn to read as root.
            case "http-proxy", "socks-proxy":
                guard words.count <= 2 else { throw Invalid("A proxy that needs a login is not supported.") }
            default: break
            }
            // Written again from its words, so that openvpn reads exactly what was checked.
            out.append(([name] + words.map(quoted)).joined(separator: " "))
        }
    }

    private static func contents(of file: String, for name: String, read: (String) throws -> Data) throws -> [String] {
        guard let data = try? read(file) else { throw Invalid("Can’t read \(file), which the configuration names. Keep it next to the .ovpn file.") }
        guard data.count < 1 << 20 else { throw Invalid("\(file) is too large.") }
        let text = name == "pkcs12" ? data.base64EncodedString(options: .lineLength64Characters) : String(decoding: data, as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Certificates often carry a readable dump before the PEM part; openvpn skips it.
    private static func block(_ tag: String, _ body: [String]) -> [String] {
        ["<\(tag)>"] + body.filter { !$0.isEmpty && !$0.hasPrefix("</") } + ["</\(tag)>"]
    }

    /// Splits a line as openvpn does: quotes group, a backslash escapes outside single quotes, # and ; begin a comment.
    static func words(_ line: String) throws -> [String] {
        var out: [String] = [], word: String?, quote: Character?, escaped = false
        for c in line {
            if escaped { word = (word ?? "") + String(c); escaped = false; continue }
            if c == "\\" && quote != "'" { escaped = true; word = word ?? ""; continue }
            if let q = quote { if c == q { quote = nil } else { word = (word ?? "") + String(c) }; continue }
            if c == " " || c == "\t" { if let w = word { out.append(w) }; word = nil; continue }
            if word == nil && (c == "#" || c == ";") { break }
            if c == "\"" || c == "'" { quote = c; word = word ?? ""; continue }
            word = (word ?? "") + String(c)
        }
        guard quote == nil, !escaped else { throw Invalid("The configuration has an unfinished quote: \(line)") }
        if let w = word { out.append(w) }
        return out
    }

    /// Also right for the management socket, which reads words the same way.
    static func quoted(_ word: String) -> String {
        if !word.isEmpty, word.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-._:/@,=+".unicodeScalars.contains($0)) }) { return word }
        return "\"" + word.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
    }
}
