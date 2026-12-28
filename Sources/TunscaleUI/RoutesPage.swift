import SwiftUI
import TunscaleCore

private struct RouteWarning: View {
    let duplicate: Bool
    var body: some View {
        Image(systemName: duplicate ? "exclamationmark.circle" : "exclamationmark.triangle")
            .foregroundStyle(duplicate ? Color.red : .orange)
            .accessibilityLabel(duplicate ? "Same prefix" : "Nested subnet")
    }
}

private struct RouteNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8).padding(.vertical, 3)
    }
}

struct RouteSummary: View {
    let model: PanelModel
    let report: RouteReport

    var body: some View {
        PanelSection(title: "VPN routes · IPv4") {
            LinkRow(title: "All Routes", detail: "\(report.routes.count) total") { model.showRoutes() }
            ForEach(report.sources.indices, id: \.self) { i in
                let source = report.sources[i]
                let count = report.routes.filter { $0.id.source == i }.count
                let info = [report.interfaces[i], String(count)].compactMap { $0 }.joined(separator: " · ")
                LinkRow(title: source.name, detail: info) { model.showRoutes(source: i) }
                    .help(source.address ?? source.name)
            }
            if report.pairs > 0 {
                Button { model.showRoutes(overlaps: true) } label: {
                    HStack {
                        RouteWarning(duplicate: report.routes.contains { $0.duplicate })
                        Text("Overlaps")
                        Spacer()
                        Text(report.pairs == 1 ? "1 pair" : "\(report.pairs) pairs").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8).frame(height: 31).contentShape(.rect)
                }.buttonStyle(.plain)
            }
            if report.sources.isEmpty {
                RouteNote("No connected VPNs.")
            } else if !report.tableAvailable || report.interfaces.contains(nil) {
                RouteNote("Some tunnel entries could not be verified against the macOS routing table.")
            } else {
                let known = report.routes.filter { $0.origin != nil }
                let installed = known.filter { $0.installed == true }.count
                if !known.isEmpty {
                    RouteNote("\(installed) of \(known.count) reported prefixes have an exact match on their tunnel.")
                }
                if known.count < report.routes.count {
                    RouteNote("Includes local or unattributed tunnel entries.")
                }
            }
        }
    }
}

struct RoutesPage: View {
    @Bindable var model: PanelModel

    var body: some View {
        PageTitle(title: model.overlapsOnly ? "Overlaps" : "IPv4 Routes") { model.page = .routesSummary }
        Divider()
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find IP, network or source", text: $model.routeQuery).textFieldStyle(.plain)
            if !model.routeQuery.isEmpty {
                Button { model.routeQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(7).background(.secondary.opacity(0.09), in: .rect(cornerRadius: 8)).padding(.horizontal, 5)
        Picker("Show routes", selection: $model.overlapsOnly) {
            Text("All").tag(false)
            Text("Overlaps").tag(true)
        }.labelsHidden().pickerStyle(.segmented).controlSize(.regular).padding(.horizontal, 5)
        if let report = model.report {
            if let i = model.routeSource, report.sources.indices.contains(i) {
                Button { model.routeSource = nil } label: {
                    Label(report.sources[i].name, systemImage: "xmark.circle.fill").lineLimit(1)
                }.buttonStyle(.plain).foregroundStyle(Color.accentColor).padding(.horizontal, 8).help("Show all VPNs")
            }
            list(report)
        }
    }

    private func list(_ report: RouteReport) -> some View {
        let rows = report.routes.filter {
            (model.routeSource == nil || model.routeSource == $0.id.source) &&
                (!model.overlapsOnly || !$0.peers.isEmpty) && report.matches($0, model.routeQuery)
        }
        let groups = Dictionary(grouping: rows, by: { $0.id.source })
        let limit = min(420, (NSScreen.main?.visibleFrame.height ?? 800) - 330)
        return VStack(spacing: 4) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if rows.isEmpty {
                        RouteNote(model.routeQuery.isEmpty ? (model.overlapsOnly ? "No overlaps found." : "No IPv4 routes available.") : "No matches")
                    }
                    ForEach(groups.keys.sorted(), id: \.self) { i in
                        HStack {
                            Image(systemName: report.sources[i].name == "Tailscale" ? "point.3.connected.trianglepath.dotted" : "lock")
                            Text(report.sources[i].name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(report.interfaces[i] ?? "Unknown")
                        }
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).frame(height: 29)
                        ForEach(groups[i] ?? []) { row in
                            Button { model.showRoute(row.id) } label: {
                                PanelLine(title: row.id.prefix.description) {
                                    if row.origin == nil { Text("Local table").font(.caption).foregroundStyle(.secondary) }
                                    if !row.peers.isEmpty { RouteWarning(duplicate: row.duplicate) }
                                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(height: min(max(60, limit), max(40, CGFloat(rows.count * 31 + groups.count * 29))))
            if rows.contains(where: { !$0.peers.isEmpty }) {
                Divider()
                HStack(spacing: 5) {
                    RouteWarning(duplicate: true)
                    Text("Same prefix")
                    Spacer()
                    RouteWarning(duplicate: false)
                    Text("Nested subnet")
                }.font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 3)
            }
        }
    }
}

struct RouteDetails: View {
    let model: PanelModel
    let id: TunnelRoute.ID

    var body: some View {
        PageTitle(title: "Route Details") { model.page = .routes }
        Divider()
        if let report = model.report, let route = report.routes.first(where: { $0.id == id }) {
            details(report, route)
        } else { RouteNote("Route no longer available.") }
    }

    @ViewBuilder private func details(_ report: RouteReport, _ route: TunnelRoute) -> some View {
        let source = report.sources[id.source]
        let device = report.interfaces[id.source]
        let status = route.installed.map { $0 ? "Installed" : "No exact match" } ?? "Unknown"
        VStack(alignment: .leading, spacing: 0) {
            Button { model.copyText(id.prefix.description) } label: {
                HStack {
                    Text(id.prefix.description).font(.system(size: 16, weight: .semibold)).monospacedDigit()
                    Image(systemName: model.copied == id.prefix.description ? "checkmark" : "doc.on.doc").foregroundStyle(.secondary)
                }.padding(.horizontal, 8).frame(height: 30)
            }.buttonStyle(.plain).help("Copy network")
            ValueLine(title: "Source", value: source.name)
            ValueLine(title: source.name == "Tailscale" ? "Reported by" : "Pushed by", value: route.origin ?? "Unknown")
            ValueLine(title: "macOS table", value: [status, device].compactMap { $0 }.joined(separator: " · "))
            if route.origin == nil { RouteNote("Found on this tunnel. The table alone does not identify who supplied the route.") }
        }
        Divider()
        if route.peers.isEmpty {
            RouteNote("No overlap found with another VPN.")
        } else {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(route.peers, id: \.self) { other in
                    let same = id.prefix == other.prefix
                    HStack {
                        RouteWarning(duplicate: same)
                        Text(same ? "Same prefix on both VPNs" : "Nested subnet").fontWeight(.semibold)
                    }.padding(.horizontal, 8).padding(.top, 5)
                    LinkRow(title: other.prefix.description, detail: report.sources[other.source].name) { model.showRoute(other) }
                    if !same {
                        let narrow = id.prefix.length > other.prefix.length ? id.prefix : other.prefix
                        let wide = narrow == id.prefix ? other.prefix : id.prefix
                        rangeBar(wide, narrow)
                        RouteNote("Shared range: \(narrow.range)")
                    }
                }
            }
        }
        destinations(report, route)
    }

    private func rangeBar(_ wide: IPv4Prefix, _ narrow: IPv4Prefix) -> some View {
        let fraction = narrow.fraction(of: wide)
        return VStack(spacing: 4) {
            GeometryReader { geo in
                let width = geo.size.width
                let segment = min(width, max(2, width * (fraction.upperBound - fraction.lowerBound)))
                Capsule().fill(Color.accentColor.opacity(0.18))
                Capsule().fill(.orange).frame(width: segment)
                    .offset(x: min(width - segment, width * fraction.lowerBound))
            }.frame(height: 8)
            HStack {
                Text(wide.startAddress)
                Spacer()
                Text(wide.endAddress)
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 8).padding(.vertical, 4)
    }

    private func destinations(_ report: RouteReport, _ route: TunnelRoute) -> some View {
        let other = route.peers.first { $0.prefix != id.prefix }?.prefix
        let narrow = [id.prefix, other].compactMap { $0 }.max { $0.length < $1.length } ?? id.prefix
        let wide = narrow == id.prefix ? other : id.prefix
        var examples = [narrow.example]
        if let outside = wide?.outside(narrow) { examples.append(outside) }
        let query = model.routeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.prefix.contains(query), !examples.contains(query) { examples.insert(query, at: 0) }
        let addresses = examples
        return PanelSection(title: "Current macOS route") {
            ForEach(addresses, id: \.self) { address in
                let iface = model.destinations[address]
                let name = iface.flatMap { value in report.interfaces.firstIndex(of: value).map { report.sources[$0].name } }
                let value = [name, iface].compactMap { $0 }.joined(separator: " · ")
                ValueLine(title: address, value: value.isEmpty ? "Checking…" : value)
            }
        }.task(id: id) {
            for ip in addresses {
                let result = await model.lookupRoute(ip)
                guard !Task.isCancelled, model.page == .route(id) else { return }
                model.destinations[ip] = result ?? "Unavailable"
            }
        }
    }
}
