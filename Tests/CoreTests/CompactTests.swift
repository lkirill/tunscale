import Foundation
import Testing
@testable import TunscaleCore

struct CompactTests {
    @Test func readsSplitDNSAndInterfaceRoutes() {
        let snapshot = NetworkSnapshot(dns: """
            DNS configuration
            resolver #1
              search domain[0] : test.example
              search domain[1] : corp.example
              nameserver[0] : 100.100.100.100
              nameserver[1] : fd7a:115c:a1e0::53
            resolver #2
              domain : local
              options : mdns
            resolver #3
              domain   : corp.example
              nameserver[0] : 10.1.1.1
            DNS configuration (for scoped queries)
            resolver #1
              search domain[0] : scoped.example
              nameserver[0] : 192.168.1.1
            """, table: """
            Destination Gateway Flags Netif Expire
            default 192.168.1.1 UGScg en0
            100.64/10 link#33 USc utun2
            100.100.100.100/32 link#33 USc utun2
            10.1/16 10.2.0.1 UGSc utun3
            10.1.0.5 link#13 UHLWI utun3
            """, interfaces: [:])
        #expect(snapshot.searchDomains == ["test.example", "corp.example"])
        #expect(snapshot.resolvers.map(\.domain) == ["Default", "corp.example"])
        #expect(snapshot.resolvers.first?.servers == ["100.100.100.100", "fd7a:115c:a1e0::53"])
        #expect(snapshot.routes == ["utun2": 2, "utun3": 1, "en0": 1])
        #expect(snapshot.routesAvailable)
    }
}
