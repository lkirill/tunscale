import Foundation
import Darwin

/// A read-only view of the Mac's unscoped DNS resolvers and IPv4 routing table.
public struct NetworkSnapshot: Sendable {
    public struct Resolver: Sendable {
        public var domain: String
        public var servers: [String]
    }
    public let resolvers: [Resolver]
    public let searchDomains: [String]
    public let interfaces: [String: String]
    public let routes: [String: Int]
    public let networks: [String: Set<IPv4Prefix>]
    public let routesAvailable: Bool

    public init(dns: String, table: String, interfaces: [String: String]) {
        self.interfaces = interfaces
        var entries: [Resolver] = []
        var suffixes: [String] = []
        for block in dns.components(separatedBy: "DNS configuration (for scoped queries)")[0]
            .components(separatedBy: "resolver #").dropFirst() {
            var entry = Resolver(domain: "Default", servers: [])
            for line in block.split(whereSeparator: \.isNewline) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if key.hasPrefix("search domain["), !value.isEmpty, !suffixes.contains(value) {
                    suffixes.append(value)
                }
                if key == "domain" { entry.domain = value }
                if key.hasPrefix("nameserver[") { entry.servers.append(value) }
            }
            if !entry.servers.isEmpty { entries.append(entry) }
        }
        resolvers = entries
        searchDomains = suffixes
        var entriesByInterface: [String: Set<IPv4Prefix>] = [:]
        var counts: [String: Int] = [:]
        for line in table.split(whereSeparator: \.isNewline) {
            let f = line.split(whereSeparator: \.isWhitespace)
            guard f.count >= 4, f[0] != "Destination", f[2].contains("U"), !f[2].contains("W") else { continue }
            counts[String(f[3]), default: 0] += 1
            if let prefix = IPv4Prefix(String(f[0]), abbreviated: true) {
                entriesByInterface[String(f[3]), default: []].insert(prefix)
            }
        }
        networks = entriesByInterface
        routes = counts
        routesAvailable = table.contains("Destination")
    }

    public static func read() async -> NetworkSnapshot {
        async let dns = Command.run("/usr/sbin/scutil", ["--dns"])
        async let table = Command.run("/usr/sbin/netstat", ["-rn", "-f", "inet"])
        return await NetworkSnapshot(dns: dns.output, table: table.status == 0 ? table.output : "", interfaces: interfaceNames())
    }

    public static func interfaceNames() -> [String: String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [:] }
        defer { freeifaddrs(head) }
        var result: [String: String] = [:]
        var cursor = head
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            guard let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                result[ip] = String(cString: item.ifa_name)
            }
        }
        return result
    }
}
