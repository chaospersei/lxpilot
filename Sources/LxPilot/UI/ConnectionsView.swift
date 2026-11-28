import SwiftUI
import AppKit

/// One table row: the connection plus what the page works out for it. Everything a column sorts
/// by is stored, not computed: a sort reads each key thousands of times.
struct ConnectionRow: Identifiable {
    let connection: ClashConnection
    let app: ProcessApps.Entry?
    let rate: Double
    /// Leaves through a proxy rather than a direct outbound.
    let proxied: Bool
    let started: Date?
    let hostText: String
    let appName: String
    let exit: String
    let ruleText: String
    let totalBytes: Int64
    let startStamp: Double
    let connectionID: String
    /// The row's place in the table, and its identity there. A row that is the same *place* with
    /// other content costs the table a redraw of that row; a row that is the same *connection* at
    /// another place costs it a move, and a sort by speed moves most rows every second — measured
    /// at 0.2 s of main-thread work per update for 1000 connections.
    var slot = 0

    var id: Int { slot }

    init(connection: ClashConnection, app: ProcessApps.Entry?, rate: Double, proxied: Bool, started: Date?) {
        self.connection = connection
        self.app = app
        self.rate = rate
        self.proxied = proxied
        self.started = started
        hostText = connection.hostText
        appName = app?.name ?? ""
        exit = connection.chains?.first ?? ""
        ruleText = connection.ruleText
        totalBytes = connection.totalBytes
        startStamp = started?.timeIntervalSinceReferenceDate ?? 0
        connectionID = connection.id
    }
}

/// Name and icon of the app behind a process path. Looked up once per path: the icon comes from
/// Launch Services, far too slow to ask for on every one-second redraw.
@MainActor
enum ProcessApps {
    struct Entry {
        let name: String
        let icon: NSImage?
    }

    private static var cache: [String: Entry] = [:]

    static func entry(for path: String?) -> Entry? {
        guard let path, !path.isEmpty else { return nil }
        if let hit = cache[path] { return hit }
        let entry: Entry
        // A helper deep inside a bundle is shown as the app the user knows it by.
        if let range = path.range(of: ".app/") {
            let bundle = String(path[..<range.lowerBound]) + ".app"
            var name = FileManager.default.displayName(atPath: bundle)
            if name.hasSuffix(".app") { name.removeLast(4) }
            entry = Entry(name: name, icon: NSWorkspace.shared.icon(forFile: bundle))
        } else {
            entry = Entry(name: (path as NSString).lastPathComponent, icon: nil)
        }
        cache[path] = entry
        return entry
    }
}

/// Parsed start times by connection id: the core sends a string, and the table asks every second.
@MainActor
private enum ConnectionStarts {
    private static var cache: [String: Date] = [:]

    static func date(for connection: ClashConnection) -> Date? {
        if let hit = cache[connection.id] { return hit }
        guard let date = connection.startDate else { return nil }
        cache[connection.id] = date
        return date
    }

    static func prune(keeping live: [ClashConnection]) {
        guard cache.count > live.count * 2 + 200 else { return }
        let ids = Set(live.map(\.id))
        cache = cache.filter { ids.contains($0.key) }
    }
}

enum ConnectionFilter: String, CaseIterable, Identifiable {
    case all, proxied, direct
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "Все"
        case .proxied: return "Через прокси"
        case .direct: return "Напрямую"
        }
    }
}

struct ConnectionsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var live: LiveStats
    @State private var query = ""
    @State private var filter: ConnectionFilter = .all
    @State private var selection: Set<String> = []

    private var allRows: [ConnectionRow] {
        let direct = state.nonProxyOutboundTags
        let rates = live.connectionRates
        ConnectionStarts.prune(keeping: live.connections)
        return live.connections.map { item in
            ConnectionRow(
                connection: item,
                app: ProcessApps.entry(for: item.metadata.processPath),
                rate: rates[item.id] ?? 0,
                proxied: item.chains?.first.map { !direct.contains($0) } ?? true,
                started: ConnectionStarts.date(for: item))
        }
    }

    private func visible(_ all: [ConnectionRow]) -> [ConnectionRow] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        var items = all
        switch filter {
        case .all: break
        case .proxied: items = items.filter(\.proxied)
        case .direct: items = items.filter { !$0.proxied }
        }
        if !needle.isEmpty {
            items = items.filter { row in
                row.hostText.lowercased().contains(needle)
                    || row.connection.chainText.lowercased().contains(needle)
                    || row.ruleText.lowercased().contains(needle)
                    || row.appName.lowercased().contains(needle)
                    || row.connection.processText.lowercased().contains(needle)
                    || (row.connection.metadata.destinationIP ?? "").contains(needle)
            }
        }
        items = ConnectionsView.sorted(items, by: state.connectionSort)
        for index in items.indices { items[index].slot = index }
        return items
    }

    /// Same order as `items.sorted(using: sort)`, several times cheaper: the keys are taken out
    /// once and plain indices are sorted. Sorting the rows themselves through `KeyPathComparator`
    /// spent most of its time copying rows and reading key paths — 0.1 s for 3000 rows, every second.
    static func sorted(_ items: [ConnectionRow], by sort: [KeyPathComparator<ConnectionRow>]) -> [ConnectionRow] {
        guard !sort.isEmpty, items.count > 1 else { return items }
        typealias Level = (Int, Int) -> ComparisonResult
        func numbers(_ value: (ConnectionRow) -> Double, _ forward: Bool) -> Level {
            let keys = items.map(value)
            return { a, b in
                keys[a] == keys[b] ? .orderedSame : ((keys[a] < keys[b]) == forward ? .orderedAscending : .orderedDescending)
            }
        }
        func texts(_ value: (ConnectionRow) -> String, _ forward: Bool) -> Level {
            let keys = items.map(value)
            return { a, b in
                let result = keys[a].localizedStandardCompare(keys[b])
                if result == .orderedSame || forward { return result }
                return result == .orderedAscending ? .orderedDescending : .orderedAscending
            }
        }
        // The column clicked last decides, the one before it breaks its ties; older clicks no
        // longer matter enough to pay for.
        let levels: [Level] = sort.prefix(2).map { comparator in
            let forward = comparator.order == .forward
            switch comparator.keyPath {
            case \ConnectionRow.rate: return numbers({ $0.rate }, forward)
            case \ConnectionRow.startStamp: return numbers({ $0.startStamp }, forward)
            case \ConnectionRow.totalBytes: return numbers({ Double($0.totalBytes) }, forward)
            case \ConnectionRow.appName: return texts({ $0.appName }, forward)
            case \ConnectionRow.exit: return texts({ $0.exit }, forward)
            case \ConnectionRow.ruleText: return texts({ $0.ruleText }, forward)
            default: return texts({ $0.hostText }, forward)
            }
        }
        // The core lists connections in no fixed order, so rows equal in the sorted columns would
        // trade places on every poll without a last word.
        let ids = items.map(\.connectionID)
        var order = Array(items.indices)
        order.sort { a, b in
            for level in levels {
                let result = level(a, b)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return ids[a] < ids[b]
        }
        return order.map { items[$0] }
    }

    /// The selection is kept by connection and shown by place, so it follows a connection as the
    /// rows around it change.
    private func slots(_ rows: [ConnectionRow]) -> Binding<Set<Int>> {
        Binding(
            get: { Set(rows.filter { selection.contains($0.connectionID) }.map(\.slot)) },
            set: { picked in selection = Set(rows.filter { picked.contains($0.slot) }.map(\.connectionID)) })
    }

    var body: some View {
        let all = allRows
        let rows = visible(all)
        VStack(alignment: .leading, spacing: 0) {
            PageHeader("Соединения") {
                Picker("", selection: $filter) {
                    ForEach(ConnectionFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!state.isRunning)
                TextField("Поиск", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 110, idealWidth: 180, maxWidth: 180)
                Button {
                    Task { await state.closeAllConnections() }
                } label: {
                    Label("Закрыть все", systemImage: "xmark.circle")
                }
                .fixedSize()
                .disabled(!state.isRunning || live.connections.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.top, 42)
            .padding(.bottom, 4)

            if !state.isRunning {
                EmptyHint(icon: "arrow.left.arrow.right", text: "Активные соединения появятся после подключения.")
            } else {
                Text(summary(all: all, shown: rows.count))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)

                table(rows)
                    .overlay {
                        if rows.isEmpty {
                            EmptyHint(icon: "arrow.left.arrow.right",
                                      text: all.isEmpty ? "Сейчас соединений нет." : "Под фильтр ничего не подходит.")
                        }
                    }
                    .background(.thinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)

                if selection.count == 1, let row = rows.first(where: { selection.contains($0.connectionID) }) {
                    ConnectionDetail(row: row, accent: state.accent) {
                        Task { await state.closeConnection(row.connectionID) }
                    } dismiss: {
                        selection = []
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private func summary(all: [ConnectionRow], shown: Int) -> String {
        let proxied = all.filter(\.proxied).count
        var text = "\(all.count) \(plural(all.count, "соединение", "соединения", "соединений"))"
        if !all.isEmpty { text += " · через прокси \(proxied) · напрямую \(all.count - proxied)" }
        if shown != all.count { text += " · показано \(shown)" }
        return text
    }

    private func table(_ rows: [ConnectionRow]) -> some View {
        // Ideal widths add up to what the narrowest window has room for: the table does not shrink
        // a column below its ideal, it scrolls sideways instead. Wider windows stretch the text
        // columns evenly up to their caps, and the address takes the rest.
        Table(rows, selection: slots(rows), sortOrder: $state.connectionSort) {
            TableColumn("Приложение", value: \ConnectionRow.appName) { (row: ConnectionRow) in
                ProcessCell(row: row)
            }
            .width(min: 90, ideal: 106, max: 160)
            TableColumn("Адрес", value: \ConnectionRow.hostText) { (row: ConnectionRow) in
                AddressCell(connection: row.connection)
            }
            .width(min: 140, ideal: 165)
            TableColumn("Маршрут", value: \ConnectionRow.exit) { (row: ConnectionRow) in
                RouteCell(row: row, accent: state.accent)
            }
            .width(min: 80, ideal: 96, max: 130)
            TableColumn("Правило", value: \ConnectionRow.ruleText) { (row: ConnectionRow) in
                Text(row.ruleText.isEmpty ? "—" : row.ruleText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(row.ruleText)
            }
            .width(min: 56, ideal: 63, max: 180)
            // Numbers sort largest first on the first click: that is what one sorts them for.
            TableColumn("Скорость", sortUsing: KeyPathComparator(\ConnectionRow.rate, order: .reverse)) { (row: ConnectionRow) in
                Text(row.rate >= 1 ? formatSpeed(row.rate) : "—")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(row.rate >= 1 ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(76)
            .alignment(.trailing)
            // The newest first: a later start is a shorter time.
            TableColumn("Время", sortUsing: KeyPathComparator(\ConnectionRow.startStamp, order: .reverse)) { (row: ConnectionRow) in
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(row.started.map { compactDuration(context.date.timeIntervalSince($0)) } ?? "—")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .width(56)
            .alignment(.trailing)
            TableColumn("Объём", sortUsing: KeyPathComparator(\ConnectionRow.totalBytes, order: .reverse)) { (row: ConnectionRow) in
                Text(formatBytes(row.totalBytes))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help("Получено \(formatBytes(row.connection.download ?? 0)), отправлено \(formatBytes(row.connection.upload ?? 0))")
            }
            .width(62)
            .alignment(.trailing)
        }
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: Int.self) { picked in
            // Places are resolved to connections now: by the time the menu item is chosen the
            // same place may hold another connection.
            let targets = rows.filter { picked.contains($0.slot) }
            if !targets.isEmpty {
                Button(targets.count == 1 ? "Закрыть соединение" : "Закрыть соединения (\(targets.count))") {
                    Task { for target in targets { await state.closeConnection(target.connectionID) } }
                }
                if targets.count == 1, let target = targets.first {
                    Button("Скопировать адрес") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(target.hostText, forType: .string)
                    }
                }
            }
        }
    }
}

/// "42 с", "3:05", "1:02:33": the table has room for the digits that matter and no more.
func compactDuration(_ interval: TimeInterval) -> String {
    let total = Int(max(interval, 0))
    if total < 60 { return "\(total) с" }
    if total < 3600 { return String(format: "%d:%02d", total / 60, total % 60) }
    return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
}

// MARK: - Cells

private struct ProcessIcon: View {
    let app: ProcessApps.Entry?
    let side: CGFloat

    var body: some View {
        if let icon = app?.icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: side, height: side)
        } else {
            Image(systemName: app == nil ? "questionmark.app.dashed" : "terminal")
                .font(.system(size: side * 0.66))
                .foregroundStyle(.tertiary)
                .frame(width: side, height: side)
        }
    }
}

private struct ProcessCell: View {
    let row: ConnectionRow

    var body: some View {
        HStack(spacing: 7) {
            ProcessIcon(app: row.app, side: 18)
            Text(row.app?.name ?? "—")
                .lineLimit(1)
                .foregroundStyle(row.app == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
        }
        .padding(.vertical, 3)
        .help(row.connection.metadata.processPath ?? "")
    }
}

private struct AddressCell: View {
    let connection: ClashConnection

    var body: some View {
        let network = connection.networkText
        let udp = network == "UDP"
        HStack(spacing: 7) {
            Text(network.isEmpty ? "—" : network)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(udp ? AnyShapeStyle(Color.teal) : AnyShapeStyle(.secondary))
                .frame(width: 30, height: 15)
                .background((udp ? Color.teal : Color.primary).opacity(udp ? 0.16 : 0.07),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text("\(Text(connection.hostLabel).fontWeight(.medium))\(Text(connection.portSuffix).foregroundStyle(.secondary))")
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(tooltip)
    }

    private var tooltip: String {
        guard let ip = connection.metadata.destinationIP, !ip.isEmpty, ip != connection.hostOnly else { return connection.hostText }
        return "\(connection.hostText)\n\(ip)"
    }
}

private struct RouteCell: View {
    let row: ConnectionRow
    let accent: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(row.proxied ? AnyShapeStyle(accent) : AnyShapeStyle(.tertiary))
                .frame(width: 6, height: 6)
            Text(row.exit.isEmpty ? "—" : row.exit)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background((row.proxied ? accent : Color.primary).opacity(row.proxied ? 0.16 : 0.06), in: Capsule())
        .help(row.connection.chainText)
    }
}

// MARK: - Details

/// Everything the core says about one connection; shown under the table for the selected row.
private struct ConnectionDetail: View {
    let row: ConnectionRow
    let accent: Color
    let close: () -> Void
    let dismiss: () -> Void

    private var fields: [(String, String)] {
        let meta = row.connection.metadata
        func endpoint(_ host: String?, _ port: String?) -> String {
            guard let host, !host.isEmpty else { return "—" }
            guard let port, !port.isEmpty else { return host }
            return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        }
        return [
            ("Источник", endpoint(meta.sourceIP, meta.sourcePort)),
            ("Назначение", endpoint(meta.destinationIP, meta.destinationPort)),
            ("Вход", meta.type ?? "—"),
            ("Цепочка", row.connection.chainText.isEmpty ? "—" : row.connection.chainText),
            ("Правило", row.ruleText.isEmpty ? "—" : row.ruleText),
            ("Начато", row.started?.formatted(date: .omitted, time: .standard) ?? "—"),
            ("Получено", formatBytes(row.connection.download ?? 0)),
            ("Отправлено", formatBytes(row.connection.upload ?? 0)),
            ("Процесс", meta.processPath?.isEmpty == false ? meta.processPath ?? "—" : "—"),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProcessIcon(app: row.app, side: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.hostText)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Text([row.app?.name, row.connection.networkText, row.proxied ? "через прокси" : "напрямую"]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Закрыть соединение", action: close)
                    .controlSize(.small)
                Button(action: dismiss) {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .help("Скрыть подробности")
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .topLeading), count: 3),
                      alignment: .leading, spacing: 8) {
                ForEach(fields, id: \.0) { field in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(field.0)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(field.1)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(field.1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .card(padding: 14)
    }
}
