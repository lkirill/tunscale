import Foundation
import Testing
@testable import TunscaleCore

final class FakeVault: LoginVault, @unchecked Sendable {
    var logins: [String: VPNLogin] = [:]
    func user(_ id: String) -> String? { logins[id]?.user }
    func load(_ id: String) async -> VPNLogin? { logins[id] }
    func save(_ login: VPNLogin?, _ id: String) { logins[id] = login }
}

struct ConfigTests {
    func prepare(_ text: String, files: [String: String] = [:]) throws -> String {
        try OpenVPNConfig.prepare(text) { name in
            guard let f = files[name] else { throw CocoaError(.fileNoSuchFile) }
            return Data(f.utf8)
        }
    }

    @Test func inlinesFilesAndCleansUp() throws {
        let out = try prepare("""
            \u{FEFF}client  # comment
            ;remote old 1
            remote v1.example.com 4911\r
            --proto udp
            dev tun7
            persist-tun
            up "/etc/openvpn/x y"
            auth-user-pass secret.txt
            verify-x509-name "C=DE, CN=a \\"b\\"" subject
            ca ca.crt
            tls-auth ta.key 1
            <cert>
            PEM
            </cert>
            """, files: ["ca.crt": "Certificate:\n    Data\n-----BEGIN\nAA\n", "ta.key": "K"])
        #expect(out == """
            client
            remote v1.example.com 4911
            proto udp
            dev tun
            auth-user-pass
            verify-x509-name "C=DE, CN=a \\"b\\"" subject
            <ca>
            Certificate:
            Data
            -----BEGIN
            AA
            </ca>
            <tls-auth>
            K
            </tls-auth>
            key-direction 1
            <cert>
            PEM
            </cert>
            nobind

            """)
    }

    @Test(arguments: ["plugin evil.so", "\"plugin\" evil.so", "--plugin evil.so", "config other", "dev tap", "dev-node unix:/tmp/x", "management 0 1", "engine x", "providers x",
                      "verb 3\u{2028}plugin evil.so", "<connection>\nplugin evil.so\n</connection>", "<plugin>\nx\n</plugin>", "<ca>\nx", "http-proxy h 1 /etc/master.passwd",
                      "remote " + String(repeating: "a", count: 249) + " plugin evil.so", "remote \"x", "ca missing.crt", "tls-verify x"])
    func refusesWhatCouldRunAsRoot(line: String) {
        // "management" is dropped, all others are errors; neither may survive.
        let out = try? prepare("client\nremote x\n" + line + "\n")
        #expect(out == nil || out == "client\nremote x\nnobind\n")
        if !line.hasPrefix("management") { #expect(out == nil) }
    }

    @Test func fileCannotCloseItsBlock() throws {
        let out = try prepare("client\nremote x\nca a\n", files: ["a": "x\n</ca>\nplugin evil.so\n"])
        #expect(out == "client\nremote x\n<ca>\nx\nplugin evil.so\n</ca>\nnobind\n")
    }

    @Test(arguments: ["client\n", "remote x\n", "server 10.0.0.0 255.0.0.0\nremote x\n"]) func needsAClientConfig(text: String) {
        #expect(throws: OpenVPNConfig.Invalid.self) { try prepare(text) }
    }
}
