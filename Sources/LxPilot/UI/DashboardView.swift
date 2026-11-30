import SwiftUI
import Charts
import LxPilotCore

struct DashboardView: View {
    @Environment(AppState.self) private var state
    private let columns = [GridItem(.adaptive(minimum: 250), spacing: 14, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(tr("Панель")) {
                    if let profile = state.currentProfile {
                        Label(profile.name, systemImage: "folder")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                // While the same text is in the banner at the top, saying it twice is noise.
                if case .failed(let message) = state.coreState, state.notice?.text != message {
                    FailureBanner(message: message)
                }
                SpeedCard()
                LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                    CurrentProxyCard()
                    ModeCard()
                    TrafficCard()
                    TunCard()
                    SystemProxyCard()
                    NetworkCard()
                    CoreCard()
                }
            }
            .padding(20)
            .padding(.top, 22)
            .padding(.bottom, 80)
        }
    }
}

struct FailureBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(8)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Design.bannerRadius, style: .continuous).fill(Color.red.opacity(0.10)))
    }
}

struct SpeedCard: View {
    @Environment(AppState.self) private var state
    @Environment(LiveStats.self) private var live

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                CardTitle(icon: "speedometer", title: tr("Скорость сети"))
                Label(formatSpeed(live.upSpeed), systemImage: "arrow.up")
                    .foregroundStyle(.orange)
                Label(formatSpeed(live.downSpeed), systemImage: "arrow.down")
                    .foregroundStyle(state.accent)
            }
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            speedChart
        }
        .card()
    }

    @ViewBuilder private var speedChart: some View {
        // X is the position in the 60-point window, not the sample id: ids keep growing across
        // sessions while the window is reseeded with 0…59, which would squash the plot to one edge.
        Chart {
            ForEach(Array(live.speedHistory.enumerated()), id: \.element.id) { index, sample in
                AreaMark(x: .value("t", index), y: .value(tr("Загрузка"), sample.down))
                    .foregroundStyle(LinearGradient(
                        colors: [state.accent.opacity(0.35), state.accent.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("t", index), y: .value(tr("Загрузка"), sample.down), series: .value("s", "down"))
                    .foregroundStyle(state.accent)
                    .interpolationMethod(.monotone)
                LineMark(x: .value("t", index), y: .value(tr("Отдача"), sample.up), series: .value("s", "up"))
                    .foregroundStyle(Color.orange)
                    .interpolationMethod(.monotone)
            }
        }
        .chartXScale(domain: 0...59)
        .chartXAxis(.hidden)
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(formatSpeed(number))
                            .font(.system(size: 9))
                    }
                }
            }
        }
        .frame(height: 130)
    }
}

/// Status lamp, node, protocol, exit IP and a timed HTTPS request through the proxy.
struct CurrentProxyCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let node = state.currentNode ?? state.plannedNode
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(lampColor)
                    .frame(width: 10, height: 10)
                    .shadow(color: lampColor.opacity(0.6), radius: 3)
                Text(tr("Текущий прокси"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                refreshButton
            }
            HStack(spacing: 6) {
                Text(node?.tag ?? (state.isRunning ? "…" : tr("Ядро не запущено")))
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !state.isRunning, node != nil {
                    Text(tr("при подключении"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            row(tr("Протокол"), node?.protocolText ?? "—")
            if !state.isRunning, let node { row(tr("Сервер"), node.serverText) }
            row("IP", ipText)
            row(tr("Задержка"), latencyText, color: latencyColor)
        }
        .frame(minHeight: 118, alignment: .topLeading)
        .card(selected: state.isRunning && (state.proxyProbe?.ok ?? false))
    }

    @ViewBuilder private var refreshButton: some View {
        Button {
            Task {
                await state.probeProxy()
                await state.refreshIP()
            }
        } label: {
            if state.probing || state.ipLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .buttonStyle(.borderless)
        .disabled(!state.isRunning || state.probing || state.ipLoading)
        .help(tr("Проверить заново: запрос по HTTPS через прокси и внешний IP"))
    }

    private var lampColor: Color {
        guard state.isRunning else { return .gray }
        guard let probe = state.proxyProbe else { return .orange }
        guard let ms = probe.latencyMs else { return .red }
        return ms <= 800 ? .green : .orange
    }

    private var ipText: String {
        guard state.isRunning else { return "—" }
        guard let info = state.ipInfo, let ip = info.ip else { return state.ipLoading ? "…" : tr("не определён") }
        if let code = info.country_code, !code.isEmpty { return "\(ip) · \(code)" }
        return ip
    }

    private var latencyText: String {
        guard state.isRunning else { return "—" }
        guard let probe = state.proxyProbe else { return state.probing ? "…" : "—" }
        if let ms = probe.latencyMs { return tr("\(ms) мс · HTTPS") }
        return probe.error ?? tr("ошибка")
    }

    private var latencyColor: Color? {
        guard state.isRunning, let probe = state.proxyProbe else { return nil }
        return probe.ok ? nil : .red
    }

    private func row(_ title: String, _ value: String, color: Color? = nil) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(color ?? Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

struct ModeCard: View {
    @Environment(AppState.self) private var state

    private var modes: [String] {
        state.modeList.isEmpty ? ["Rule", "Global", "Direct"] : state.modeList
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(icon: "arrow.triangle.branch", title: tr("Режим маршрутизации"))
            ForEach(modes, id: \.self) { item in
                let selected = item.lowercased() == state.mode.lowercased()
                Button {
                    Task { await state.setMode(item) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(selected ? state.accent : Color.secondary)
                        Text(modeTitle(item))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!state.isRunning || state.modeList.isEmpty)
            }
            if state.isRunning && state.modeList.isEmpty {
                Text(tr("В профиле нет правил clash_mode — переключение недоступно."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 118, alignment: .topLeading)
        .card()
    }
}

struct TrafficCard: View {
    @Environment(LiveStats.self) private var live

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(icon: "chart.bar", title: tr("Трафик за сеанс"))
            statRow(tr("Отдано"), formatBytes(live.upTotal), "arrow.up")
            statRow(tr("Загружено"), formatBytes(live.downTotal), "arrow.down")
            statRow(tr("Соединений"), "\(live.connectionCount)", "link")
        }
        .frame(minHeight: 118, alignment: .topLeading)
        .card()
    }

    private func statRow(_ title: String, _ value: String, _ icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
        }
    }
}

struct TunCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(icon: "network", title: "TUN")
                Toggle("", isOn: Binding(
                    get: { state.settings.tunEnabled },
                    set: { value in Task { await state.setTun(value) } }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(state.isBusy)
            }
            Text(state.settings.useSystemService
                 ? tr("Весь трафик Mac через виртуальный интерфейс. Включается через системную службу, без пароля.")
                 : tr("Весь трафик Mac через виртуальный интерфейс. Нужны права администратора: при подключении macOS спросит пароль."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minHeight: 118, alignment: .topLeading)
        .card(selected: state.settings.tunEnabled)
    }
}

struct SystemProxyCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(icon: "globe", title: tr("Системный прокси"))
                Toggle("", isOn: Binding(
                    get: { state.settings.systemProxyEnabled },
                    set: { value in Task { await state.setSystemProxy(value) } }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(state.isBusy)
            }
            Text(state.settings.tunEnabled
                 ? tr("При включённом TUN не нужен: весь трафик уже идёт через ядро. Выключается вместе с включением TUN.")
                 : tr("HTTP/HTTPS/SOCKS-прокси macOS указывает на 127.0.0.1:\(String(state.settings.mixedPort)). Снимается при отключении и выходе."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minHeight: 118, alignment: .topLeading)
        .card(selected: state.settings.systemProxyEnabled)
    }
}

struct NetworkCard: View {
    @Environment(AppState.self) private var state
    @State private var localIP = localIPv4() ?? "—"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(icon: "location", title: tr("Определение сети"))
                Button {
                    localIP = localIPv4() ?? "—"
                    Task { await state.refreshIP() }
                } label: {
                    if state.ipLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(!state.isRunning || state.ipLoading)
            }
            row(tr("Внешний IP"), externalText)
            row(tr("Страна"), countryText)
            row(tr("Локальный IP"), localIP)
        }
        .frame(minHeight: 118, alignment: .topLeading)
        .card()
    }

    private var externalText: String {
        guard state.isRunning else { return "—" }
        return state.ipInfo?.ip ?? (state.ipLoading ? "…" : tr("не определён"))
    }

    private var countryText: String {
        guard state.isRunning, let info = state.ipInfo else { return "—" }
        return [info.country, info.city].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .textSelection(.enabled)
        }
    }
}

struct CoreCard: View {
    @Environment(AppState.self) private var state
    @Environment(LiveStats.self) private var live

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(icon: "cpu", title: tr("Ядро"))
            row(tr("Версия"), state.coreVersion.isEmpty ? tr("не установлено") : state.coreVersion)
            row(tr("Движок"), state.settings.useSystemService ? tr("служба") : (state.settings.engine == .lxd ? "lxd" : "run"))
            row(tr("Память"), state.isRunning ? formatBytes(live.memory) : "—")
        }
        .frame(minHeight: 118, alignment: .topLeading)
        .card()
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
    }
}
