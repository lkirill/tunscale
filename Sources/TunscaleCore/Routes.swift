import Foundation

/// A canonical IPv4 network. Darwin netstat abbreviates network destinations
/// (10, 172.16, 10.64/10) but prints host routes in full.
public struct IPv4Prefix: Hashable, Sendable, Comparable, CustomStringConvertible {
    let base: UInt32
    public let length: Int
    var last: UInt32 { base | (UInt32.max >> length) }

    static func number(_ text: String, abbreviated: Bool = false) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 4, abbreviated || parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(n)
        }
        return result << (8 * (4 - parts.count))
    }

    public init?(_ text: String, abbreviated: Bool = false) {
        let raw = abbreviated && text == "default" ? "0/0" : text
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let ip = Self.number(String(parts[0]), abbreviated: abbreviated) else { return nil }
        let bits = parts.count == 2 ? Int(parts[1]) : (1 + parts[0].filter { $0 == "." }.count) * 8
        guard let bits, (0...32).contains(bits) else { return nil }
        length = bits
        base = ip & (UInt32.max << (32 - bits))
    }

    static func ip(_ n: UInt32) -> String {
        [24, 16, 8, 0].map { String((n >> $0) & 255) }.joined(separator: ".")
    }
    public var description: String { "\(Self.ip(base))/\(length)" }
    public var range: String { length == 32 ? Self.ip(base) : Self.ip(base) + " – " + Self.ip(last) }
    public func contains(_ ip: String) -> Bool { Self.number(ip).map { base <= $0 && $0 <= last } ?? false }
    public func overlaps(_ p: Self) -> Bool { base <= p.last && p.base <= last }
    public static func < (a: Self, b: Self) -> Bool { (a.base, a.length) < (b.base, b.length) }

    public var startAddress: String { Self.ip(base) }
    public var endAddress: String { Self.ip(last) }
    public func fraction(of wider: Self) -> ClosedRange<Double> {
        let span = Double(wider.last) - Double(wider.base) + 1
        let start = (Double(base) - Double(wider.base)) / span
        let end = (Double(last) - Double(wider.base) + 1) / span
        return start...end
    }

    public var example: String { Self.ip(length < 31 ? base + 1 : base) }
    public func outside(_ other: Self) -> String? {
        guard length < other.length, overlaps(other) else { return nil }
        return Self.ip(base == other.base ? other.last + 1 : other.base - 1)
    }
}

public struct RouteSource: Sendable {
    public let name: String
    public let address: String?
    public let announcements: [IPv4Prefix: String]
    public init(name: String, address: String?, announcements: [IPv4Prefix: String]) {
        self.name = name
        self.address = address
        self.announcements = announcements
    }
}

public struct TunnelRoute: Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        public let source: Int
        public let prefix: IPv4Prefix
    }
    public let id: ID
    public let origin: String?
    public let installed: Bool?
    public var peers: [ID] = []
    public var duplicate: Bool { peers.contains { $0.prefix == id.prefix } }
}

public struct RouteReport: Sendable {
    public let sources: [RouteSource]
    public let interfaces: [String?]
    public let routes: [TunnelRoute]
    public let pairs: Int
    public let tableAvailable: Bool

    public init(snapshot: NetworkSnapshot, sources: [RouteSource]) {
        self.sources = sources
        tableAvailable = snapshot.routesAvailable
        interfaces = sources.map { $0.address.flatMap { snapshot.interfaces[$0] } }
        var rows: [TunnelRoute] = []
        var count = 0
        for (index, source) in sources.enumerated() {
            let installed = interfaces[index].flatMap { snapshot.routesAvailable ? snapshot.networks[$0, default: []] : nil }
            let previous = rows.count
            for prefix in Set(source.announcements.keys).union(installed ?? []).sorted() {
                let id = TunnelRoute.ID(source: index, prefix: prefix)
                var row = TunnelRoute(id: id, origin: source.announcements[prefix], installed: installed?.contains(prefix))
                for i in 0..<previous where rows[i].id.prefix.overlaps(prefix) {
                    rows[i].peers.append(id)
                    row.peers.append(rows[i].id)
                    count += 1
                }
                rows.append(row)
            }
        }
        routes = rows
        pairs = count
    }

    public func matches(_ row: TunnelRoute, _ text: String) -> Bool {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let i = row.id.source
        if IPv4Prefix.number(q) != nil { return row.id.prefix.contains(q) }
        return q.isEmpty || [row.id.prefix.description, sources[i].name, interfaces[i] ?? "", row.origin ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(q) }
    }

    public static func lookup(_ ip: String) async -> String? {
        guard let n = IPv4Prefix.number(ip) else { return nil }
        let result = await Command.run("/sbin/route", ["-n", "get", "-inet", IPv4Prefix.ip(n)])
        guard result.status == 0 else { return nil }
        for line in result.output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 2, fields[0] == "interface:" { return String(fields[1]) }
        }
        return nil
    }
}
