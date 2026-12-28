import Testing
@testable import TunscaleCore

struct RouteTests {
    @Test func networksAndBoundaries() throws {
        let wide = try #require(IPv4Prefix("10.42.1.1/16"))
        let small = try #require(IPv4Prefix("10.42.64/18", abbreviated: true))
        #expect(wide.description == "10.42.0.0/16")
        #expect(small.fraction(of: wide) == 0.25...0.5)
        #expect(small.contains("10.42.127.255") && !small.contains("10.42.128.0"))
        #expect(IPv4Prefix("default", abbreviated: true)?.contains("255.255.255.255") == true)
        #expect(IPv4Prefix("172.16", abbreviated: true)?.description == "172.16.0.0/16")
        #expect(IPv4Prefix("255.255.255.255")?.range == "255.255.255.255")
        for bad in ["10.0.0.256", "fd7a::1", "10.1/24", "10.0.0.0/33", "10.0.0.0/-1", ""] {
            #expect(IPv4Prefix(bad) == nil)
        }
    }

    @Test func matchesTableAndGroupsPairs() throws {
        let snapshot = NetworkSnapshot(dns: "", table: """
            Destination Gateway Flags Netif
            10.42 link#10 USc utun2
            10.42.64/18 link#14 USc utun4
            10.42.64.5 link#14 UHW utun4
            192.168.10 link#10 USc utun2
            10.0.0.1 link#10 UH utun2
            10 link#3 USc en0
            """, interfaces: ["a":"utun2", "b":"utun4"])
        let same = try #require(IPv4Prefix("192.168.10.0/24"))
        let report = RouteReport(snapshot: snapshot, sources: [
            RouteSource(name: "Tailscale", address: "a", announcements: [same: "home"]),
            RouteSource(name: "OpenVPN", address: "b", announcements: [same: "demo"])
        ])
        #expect(report.routes.count == 5 && report.pairs == 2)
        #expect(report.routes.filter { report.matches($0, "10.42.64.5") }.count == 2)
        #expect(report.routes.filter { $0.duplicate }.count == 2)
        #expect(report.routes.filter { $0.installed == false }.map(\.origin) == ["demo"])
        #expect(report.routes.filter { report.matches($0, "HOME") }.count == 1)
        let missing = RouteReport(snapshot: NetworkSnapshot(dns: "", table: "", interfaces: [:]), sources: report.sources)
        #expect(missing.routes.allSatisfy { $0.installed == nil })
    }
}
