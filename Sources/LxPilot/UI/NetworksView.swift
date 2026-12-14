import SwiftUI
import LxPilotCore

/// Wi-Fi rules: joining a listed network switches the VPN on or off.
struct NetworksView: View {
    @Environment(AppState.self) private var state
    @State private var manualEntry = false
    @State private var manualName = ""

    private let columns = [GridItem(.adaptive(minimum: 320), spacing: 14, alignment: .top)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(tr("Сети")) {
                AddNetworkMenu(manualEntry: $manualEntry)
            }
            .pageHeaderInsets(bottom: 6)

            Text(state.settings.wifiMode == .routing
                 ? tr("Ядро работает в любой сети, а сеть Wi-Fi решает, куда идут маршруты: через VPN по обычным правилам или все напрямую. Пока новая сеть не опознана, действуют обычные правила. Правила работают, пока LxPilot запущен.")
                 : tr("При подключении Mac к сети Wi-Fi из списка VPN включается или отключается сам. Правило срабатывает в момент входа в сеть: ручное переключение после этого действует, пока сеть не сменится. Правила работают, пока LxPilot запущен."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    WiFiModeCard()
                    CurrentNetworkCard()
                    DefaultNetworkCard()
                    if manualEntry { manualRow }
                    rulesGrid
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 30)
            }
        }
        .task {
            await state.refreshWiFi()
            await state.loadKnownNetworks()
        }
    }

    @ViewBuilder private var rulesGrid: some View {
        if state.settings.wifiRules.isEmpty {
            EmptyHint(icon: "wifi",
                      text: tr("Добавьте сеть: текущую, одну из сохранённых на этом Mac или по имени. Затем выберите, что делать при входе в неё. Для всех прочих сетей действует выбор в плитке «Остальные сети»."))
                .frame(maxWidth: .infinity)
                .padding(.top, 30)
        } else {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                ForEach(state.settings.wifiRules) { rule in
                    WiFiRuleCard(rule: rule)
                }
            }
        }
    }

    private var manualRow: some View {
        HStack(spacing: 10) {
            TextField(tr("Имя сети (SSID), с учётом регистра"), text: $manualName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(addManual)
            Button(tr("Добавить"), action: addManual)
                .disabled(manualName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button(tr("Отмена")) {
                manualEntry = false
                manualName = ""
            }
        }
        .card(padding: 14)
    }

    private func addManual() {
        let name = manualName
        manualName = ""
        manualEntry = false
        Task { await state.addWiFiRule(ssid: name) }
    }
}

struct AddNetworkMenu: View {
    @Environment(AppState.self) private var state
    @Binding var manualEntry: Bool

    var body: some View {
        let listed = Set(state.settings.wifiRules.map(\.ssid))
        let saved = state.knownNetworks.filter { !listed.contains($0) && $0 != state.currentSSID }
        Menu {
            if let current = state.currentSSID, !listed.contains(current) {
                Button {
                    Task { await state.addWiFiRule(ssid: current) }
                } label: {
                    Label(tr("Текущая: \(current)"), systemImage: "wifi")
                }
            }
            Button {
                manualEntry = true
            } label: {
                Label(tr("Ввести имя…"), systemImage: "character.cursor.ibeam")
            }
            if !saved.isEmpty {
                Divider()
                Text(tr("Сохранённые на этом Mac"))
                ForEach(saved, id: \.self) { name in
                    Button(name) {
                        Task { await state.addWiFiRule(ssid: name) }
                    }
                }
            }
        } label: {
            Label(tr("Добавить"), systemImage: "plus")
        }
        .menuStyle(.borderedButton)
        .fixedSize()
    }
}

/// How the rules act: stop and start the core, or keep it running and switch its routes.
struct WiFiModeCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: state.settings.wifiMode == .routing ? "arrow.triangle.branch" : "power")
                .font(.system(size: 20))
                .foregroundStyle(state.accent)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("Что делают правила"))
                    .font(.system(size: 14, weight: .semibold))
                Text(explanation)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Picker("", selection: Binding(
                get: { state.settings.wifiMode },
                set: { value in Task { await state.setWiFiMode(value) } })) {
                ForEach(WiFiMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .card(padding: 14)
    }

    private var explanation: String {
        #if LXPILOT_PRIVATE
        if state.protection != nil {
            return state.settings.wifiMode == .routing
                ? tr("В режиме «Напрямую» выбранные цели остаются под защитой. Остальной трафик идёт напрямую.")
                : tr("Правила управляют VPN по профилю. Защита выбранных целей работает отдельно.")
        }
        #endif
        return state.settings.wifiMode == .routing
            ? tr("Ядро не останавливается. В сети с действием «Напрямую» всё, включая правила приложений, идёт мимо VPN; прокси-порт продолжает работать.")
            : tr("В сети с действием «Отключать VPN» ядро останавливается, с действием «Включать VPN» — запускается.")
    }
}

/// Which network the Mac is on now, what its rule says, and what a rule did last.
struct CurrentNetworkCard: View {
    @Environment(AppState.self) private var state
    @State private var refreshing = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: state.wifiUnknown ? "wifi.exclamationmark" : (state.currentSSID == nil ? "wifi.slash" : "wifi"))
                .font(.system(size: 20))
                .foregroundStyle(state.currentSSID == nil || state.wifiUnknown ? Color.secondary : state.accent)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(state.wifiUnknown ? tr("Имя Wi-Fi недоступно") : (state.currentSSID ?? tr("Wi-Fi не подключён")))
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(networkStatus)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if state.wifiUnknown {
                    Button(tr("Разрешить доступ к имени Wi-Fi")) { state.requestNetworkName() }
                        .controlSize(.small)
                }
                if let note = state.wifiNote, !state.protectionOwnsNetwork, !state.wifiUnknown {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Button {
                Task { @MainActor in
                    refreshing = true
                    await state.refreshWiFi()
                    refreshing = false
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(refreshing)
            .help(tr("Определить сеть заново"))
        }
        .card(padding: 14)
    }

    private var networkStatus: String {
        #if LXPILOT_PRIVATE
        if let protection = state.protection {
            switch protection.phase {
            case .home: return tr("Защита через LxWrt")
            case .active where state.roadOwner == nil: return tr("Защита через LxPilot")
            default: return state.vpnOnlyStatus
            }
        }
        #endif
        let routing = state.settings.wifiMode == .routing
        if state.wifiUnknown {
            return routing ? tr("Wi-Fi подключён, но имя сети получить не удалось. Попытки продолжаются; до тех пор маршруты обычные.")
                           : tr("Wi-Fi подключён, но имя сети получить не удалось. Попытки продолжаются; до тех пор правила не применяются.")
        }
        guard state.currentSSID != nil else { return tr("Правила не применяются.") }
        guard let rule = state.wifiRule(for: state.currentSSID) else {
            return routing ? tr("Для этой сети правила нет: маршруты обычные, VPN не запускаем.") : tr("Для этой сети правила нет: VPN не трогаем.")
        }
        let source = state.hasOwnWiFiRule(state.currentSSID) ? tr("Правило сети") : tr("Как для остальных сетей")
        switch (rule.action, routing) {
        case (.connect, false): return tr("\(source): включать VPN при входе в сеть.")
        case (.disconnect, false): return tr("\(source): отключать VPN при входе в сеть.")
        case (.connect, true): return tr("\(source): маршруты через VPN.")
        case (.disconnect, true): return tr("\(source): все маршруты напрямую.")
        }
    }
}

/// The default: what joining a Wi-Fi network without a rule of its own does.
struct DefaultNetworkCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "wifi.circle")
                .font(.system(size: 20))
                .foregroundStyle(state.settings.wifiDefault == nil ? Color.secondary : state.accent)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("Остальные сети"))
                    .font(.system(size: 14, weight: .semibold))
                Text(tr("Что делать при входе в сеть Wi-Fi, для которой ниже нет своего правила."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Picker("", selection: Binding(
                get: { state.settings.wifiDefault },
                set: { value in Task { await state.setWiFiDefault(value) } })) {
                Text(tr("Не трогать")).tag(WiFiAction?.none)
                ForEach(WiFiAction.allCases) { action in
                    Text(action.title(in: state.settings.wifiMode)).tag(WiFiAction?.some(action))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .card(selected: state.settings.wifiDefault != nil, padding: 14)
    }
}

struct WiFiRuleCard: View {
    @Environment(AppState.self) private var state
    let rule: WiFiRule

    var body: some View {
        let current = matchesCurrentNetwork
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "wifi")
                    .font(.system(size: 18))
                    .foregroundStyle(rule.enabled ? state.accent : Color.secondary)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(rule.ssid)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .help(rule.ssid)
                    Text(current ? tr("Вы сейчас в этой сети") : " ")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                enabledToggle
            }

            actionRow
            #if LXPILOT_PRIVATE
            Toggle(tr("Дом LxWrt"), isOn: Binding(
                get: { rule.lxWrtHome == true },
                set: { value in
                    var updated = rule
                    updated.lxWrtHome = value ? true : nil
                    Task { await state.updateWiFiRule(updated) }
                }))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help(tr("При автопереходе дом подтверждает LxWrt. Для другого Wi-Fi с таким же именем действует настройка «Остальные сети»."))
            #endif
        }
        .card(selected: rule.enabled && current, padding: 14)
        .opacity(rule.enabled ? 1 : 0.7)
    }

    private var matchesCurrentNetwork: Bool {
        #if LXPILOT_PRIVATE
        if rule.lxWrtHome == true, state.protection?.automatic == true {
            return state.protection?.phase == .home && rule.ssid == state.currentSSID
        }
        #endif
        return rule.ssid == state.currentSSID
    }

    @ViewBuilder private var enabledToggle: some View {
        Toggle("", isOn: Binding(
            get: { rule.enabled },
            set: { value in
                var updated = rule
                updated.enabled = value
                Task { await state.updateWiFiRule(updated) }
            }))
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
    }

    @ViewBuilder private var actionRow: some View {
        HStack(spacing: 10) {
            Picker("", selection: Binding(
                get: { rule.action },
                set: { value in
                    var updated = rule
                    updated.action = value
                    Task { await state.updateWiFiRule(updated) }
                })) {
                ForEach(WiFiAction.allCases) { action in
                    Text(action.title(in: state.settings.wifiMode)).tag(action)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!rule.enabled)

            Button {
                Task { await state.removeWiFiRule(rule) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(tr("Удалить правило"))
        }
    }
}
