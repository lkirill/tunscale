import Foundation
import Testing
@testable import TunscaleCore
@testable import TunscaleUI

struct DaemonTests {
    @Test func reattachUsesDaemonSettings() throws {
        let json = #"{"state":"waiting","control_url":"https://hs.example.org/","auth_url":"https://hs.example.org/register/test"}"#
        let link = try JSONDecoder().decode(RustStatus.Link.self, from: Data(json.utf8))
        #expect(link.controlServer == "https://hs.example.org")
        #expect(link.active)
        let old = try JSONDecoder().decode(RustStatus.Link.self, from: Data(#"{"state":"down"}"#.utf8))
        #expect(old.controlServer == nil)
    }

    @Test func restoreOpenVPNProfileAfterSleep() throws {
        let json = #"{"state":"needs_login","profile":"demo"}"#
        let link = try JSONDecoder().decode(RustStatus.Link.self, from: Data(json.utf8))
        #expect(link.preferredProfile(installed: ["a", "demo"], saved: "a", fallback: "a") == "demo")
        #expect(link.preferredProfile(installed: ["a", "b"], saved: "b", fallback: "a") == "b")
        #expect(link.preferredProfile(installed: [], saved: "b", fallback: nil) == nil)
    }

    @Test func saveProfileRequest() throws {
        let request = RustRequest(save: "demo", config: "client\n", replacing: true)
        let data = try JSONEncoder().encode(request)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(fields["cmd"] as? String == "save_profile")
        #expect(fields["profile"] as? String == "demo")
        #expect(fields["config"] as? String == "client\n")
        #expect(fields["replace"] as? Bool == true)
    }

    @Test func bundledDaemon() async throws {
        guard let binary = ProcessInfo.processInfo.environment["TUNSCALE_TEST_HELPER"] else { return }
        let root = URL(fileURLWithPath: "/tmp/ts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["serve",root.path]
        proc.environment = ["TS_RS_EXPERIMENT":"this_is_unstable_software","HOME":root.path]
        try proc.run()
        defer { if proc.isRunning { proc.terminate() } }
        let socket = root.appending(path: "control.sock").path
        let client = RustClient(testSocket: socket)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: socket) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let status = try await client.send(RustRequest("status"))
        #expect(status.pid == Int(proc.processIdentifier))
        #expect(status.profiles == [])
        #expect(!status.native && !status.tailscale.active && !status.openvpn.active)
        _ = try await client.send(RustRequest("up", vpn: "openvpn", profile: "missing"))
        try await Task.sleep(for: .milliseconds(150))
        let failed = try await client.send(RustRequest("status"))
        #expect(failed.openvpn.state == "failed")
        #expect(failed.openvpn.profile == "missing")
        _ = try await client.send(RustRequest("shutdown"))
        for _ in 0..<100 {
            if !proc.isRunning { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!proc.isRunning)
    }
}

extension DaemonTests {
    @Test func liveSettingsRequests() throws {
        let cases: [(RustRequest.Change, String)] = [
            (.exitNode("node-1"), #"{"exit_node":"node-1"}"#),
            (.exitNode(nil), #""clear_exit""#),
            (.trialExit("node-1"), #"{"trial_exit":"node-1"}"#),
            (.allowLAN(true), #"{"allow_lan":true}"#),
            (.dns(false), #"{"accept_dns":false}"#),
            (.routes(true), #"{"accept_routes":true}"#)
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (change, payload) in cases {
            let data = try encoder.encode(RustRequest(change: change))
            #expect(String(decoding: data, as: UTF8.self) == #"{"change":\#(payload),"cmd":"configure"}"#)
        }
    }

    @Test func exitNodeAvailability() throws {
        let json = """
        {"state":"up","exit_id":"b","active_exit_id":"b","peers":[
          {"id":"a","host":"ordinary","ip":"100.64.0.1","exit":false},
          {"id":"b","host":"exit","ip":"100.64.0.2","exit":true},
          {"id":"c","host":"offline","ip":"100.64.0.3","exit":true,"online":false},
          {"id":"d","host":"expired","ip":"100.64.0.4","exit":true,"expired":true}]}
        """
        let link = try JSONDecoder().decode(RustStatus.Link.self, from: Data(json.utf8))
        #expect(link.exitNodes.count == 3)
        #expect(link.exitNodes.filter(\.selectable).map(\.id) == ["b"])
        #expect(link.selectedExit?.host == "exit")
        #expect(!link.exitUnavailable)
        let missing = #"{"state":"up","exit_id":"gone","peers":[]}"#
        let lost = try JSONDecoder().decode(RustStatus.Link.self, from: Data(missing.utf8))
        #expect(lost.exitUnavailable)
        #expect(lost.selectedExit == nil)
    }
}

extension DaemonTests {
    @Test func controlServer() {
        let own = "https://hs.example.org"
        let official = "https://controlplane.tailscale.com"
        #expect(ControlServer.preferred(saved: nil, fallback: "") == "")
        #expect(ControlServer.preferred(saved: nil, fallback: own) == own)
        #expect(ControlServer.preferred(saved: nil, fallback: own + "/") == own)
        #expect(ControlServer.preferred(saved: nil, fallback: own) == own)
        #expect(ControlServer.preferred(saved: own, fallback: "") == own)
        #expect(ControlServer.preferred(saved: nil, fallback: "") == "")
        #expect(ControlServer.preferred(saved: official, fallback: "") == official)
        #expect(ControlServer.validated("https://user@example.org") == nil)
        #expect(ControlServer.validated(own + "?secret=value") == nil)
        #expect(ControlServer.browserURL("https://login.tailscale.com/a/test", server: own) == nil)
        #expect(ControlServer.browserURL("https://login.tailscale.com/a/test", server: official) != nil)
        #expect(ControlServer.browserURL(own + "/register/test", server: own) != nil)
    }
}

extension DaemonTests {
    @MainActor @Test func tailscaleSwitchReusesServerWithoutLoginForm() throws {
        let model = DaemonModel()
        model.server = "https://hs.example.org"
        model.dns = true
        model.routes = true
        model.key = "unused"
        let request = try #require(model.quickConnectRequest())
        #expect(model.screen == .home)
        #expect(request.cmd == "up")
        #expect(request.vpn == "tailscale")
        #expect(request.login?.control == model.server)
        #expect(request.login?.auth_key == nil)
        #expect(request.login?.routes == true)
        #expect(request.login?.dns == true)
        model.screen = .settings
        model.editServer()
        model.serverDraft = "https://other.example.org"
        #expect(model.server == "https://hs.example.org")
        #expect(model.loginOrigin == .settings)
    }

    @MainActor @Test func tailscaleSwitchAsksForMissingServer() {
        let model = DaemonModel()
        #expect(model.quickConnectRequest() == nil)
        #expect(model.screen == .mesh)
    }
}

extension DaemonTests {
    @Test func daemonDiagnosticsUseLiveRoutes() throws {
        let data = Data("""
        {"api":1,"pid":5,"native":true,"overlaps":[],
         "tailscale":{"state":"up","address":"100.64.0.1","routes":["10.42.0.0/16","10.42.0.0/16","fd00::/64"]},
         "openvpn":{"state":"up","profile":"demo","address":"10.9.0.1","routes":["10.42.64.0/18"]}}
        """.utf8)
        let sources = try JSONDecoder().decode(RustStatus.self, from: data).routeSources
        #expect(sources.map(\.name) == ["Tailscale", "OpenVPN · demo"])
        let snapshot = NetworkSnapshot(dns: "", table: "", interfaces: ["100.64.0.1":"utun2","10.9.0.1":"utun4"])
        let report = RouteReport(snapshot: snapshot, sources: sources)
        #expect(report.interfaces == ["utun2", "utun4"])
        #expect(report.routes.count == 2)
        #expect(report.pairs == 1)
    }
}

extension DaemonTests {
    @Test func headscaleNameWinsOverSystemHostname() throws {
        let data = Data("""
        {"state":"up","exit_id":"a","active_exit_id":"a","peers":[
         {"id":"a","host":"server-01","dns_name":"west.example.internal.","ip":"100.64.0.22","exit":true},
         {"id":"b","host":"vm","dns_name":"lab.example.internal","ip":"100.64.0.1","exit":true,"online":false},
         {"id":"c","host":"old-client","ip":"100.64.0.2","exit":true}]}
        """.utf8)
        let link = try JSONDecoder().decode(RustStatus.Link.self, from: data)
        #expect(link.exitNodes.map(\.name) == ["lab", "old-client", "west"])
        let selected = try #require(link.selectedExit)
        #expect(selected.name == "west")
        #expect(selected.matches("WEST"))
        #expect(selected.matches("server-01"))
        #expect(selected.matches("west.example.internal"))
        #expect(selected.matches("100.64.0.22"))
        #expect(!link.exitUnavailable)
        #expect(link.exitNodes.first?.selectable == false)
    }
}

extension DaemonTests {
    @MainActor @Test func connectOnLaunchUsesSavedSettingsAndSkipsActiveSessions() throws {
        let suite = "TunscaleLaunch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func status(_ state: String) throws -> RustStatus {
            let json = """
            {"api":1,"pid":1,"native":true,"profiles":[],"overlaps":[],
             "tailscale":{"state":"\(state)"},"openvpn":{"state":"up","profile":"demo"}}
            """
            return try JSONDecoder().decode(RustStatus.self, from: Data(json.utf8))
        }
        let first = DaemonModel(defaults: defaults)
        first.status = try status("down")
        first.server = "https://hs.example.org"
        #expect(!first.connectOnLaunch)
        #expect(first.launchRequest(conflictingVPN: false) == nil)
        first.connectOnLaunch = true

        let next = DaemonModel(defaults: defaults)
        #expect(next.connectOnLaunch)
        next.status = try status("down")
        #expect(next.launchRequest(conflictingVPN: false) == nil)
        #expect(next.screen == .home)
        next.server = first.server
        next.dns = true
        next.routes = false
        #expect(next.launchRequest(conflictingVPN: true) == nil)
        let request = try #require(next.launchRequest(conflictingVPN: false))
        #expect(request.cmd == "up" && request.vpn == "tailscale")
        #expect(request.login?.control == first.server)
        #expect(request.login?.dns == true && request.login?.routes == false)
        #expect(request.login?.auth_key == nil)
        for state in ["connecting", "up", "waiting", "needs_login"] {
            next.status = try status(state)
            #expect(next.launchRequest(conflictingVPN: false) == nil)
        }
        next.connectOnLaunch = false
        #expect(!DaemonModel(defaults: defaults).connectOnLaunch)
    }
}
