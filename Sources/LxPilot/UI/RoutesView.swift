import SwiftUI
import LxPilotCore

/// Routing editor: the common group plus switchable scenarios. Every scenario becomes a `clash_mode`
/// of the core and shows up in the mode card; edits are applied to the running core after a pause.
enum RoutesSelection: Hashable {
    case scenario(UUID)
    case profile
}

struct RoutesView: View {
    @Environment(AppState.self) private var state
    @State private var selection: RoutesSelection?

    private var routing: Binding<RoutingConfig> {
        Binding(get: { state.settings.routing }, set: { state.setRouting($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(tr("Маршруты")) {
                #if LXPILOT_PRIVATE
                VPNOnlyButton()
                #endif
                addScenarioButton
            }
            .pageHeaderInsets(bottom: 6)

            Text(tr("Сценарий — переключаемая группа правил: он появляется в «Режиме маршрутизации» на панели, его правила действуют, пока он выбран. Общие правила действуют всегда. Правила идут сверху вниз, первое совпавшее решает; что не совпало, идёт по правилам профиля (они ниже правил редактора) или по запасному маршруту сценария."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .padding(.bottom, 12)

            HStack(alignment: .top, spacing: 14) {
                sidebar

                detail
            }
            .padding(.horizontal, 20)
        }
    }

    @ViewBuilder private var addScenarioButton: some View {
        Button {
            var updated = state.settings.routing
            let scenario = RouteScenario(name: uniqueName(tr("Сценарий")))
            updated.scenarios.append(scenario)
            state.setRouting(updated)
            selection = .scenario(scenario.id)
        } label: {
            Label(tr("Сценарий"), systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
    }

    @ViewBuilder private var sidebar: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(state.settings.routing.scenarios) { scenario in
                    ScenarioTile(scenario: scenario, selected: current == .scenario(scenario.id))
                        .onTapGesture { selection = .scenario(scenario.id) }
                }
                ProfileTile(selected: current == .profile)
                    .onTapGesture { selection = .profile }
                RuleSetsCard(ruleSets: routing.ruleSets)
                TunExclusionsCard(exclude: routing.tunExclude)
            }
            .padding(.bottom, 20)
        }
        .frame(width: 290)
    }

    @ViewBuilder private var detail: some View {
        if current == .profile {
            ProfileRulesView()
        } else if case .scenario(let id) = current,
                  let index = state.settings.routing.scenarios.firstIndex(where: { $0.id == id }) {
            ScenarioEditor(scenario: routing.scenarios[index]) {
                var updated = state.settings.routing
                updated.scenarios.remove(at: index)
                state.setRouting(updated)
                selection = nil
            }
        } else {
            EmptyHint(icon: "arrow.triangle.swap", text: tr("Выберите группу слева или добавьте сценарий."))
        }
    }

    private var current: RoutesSelection? {
        if let selection {
            if case .scenario(let id) = selection, !state.settings.routing.scenarios.contains(where: { $0.id == id }) {
                return state.settings.routing.scenarios.first.map { .scenario($0.id) }
            }
            return selection
        }
        return state.settings.routing.scenarios.first.map { .scenario($0.id) }
    }

    private func uniqueName(_ base: String) -> String {
        let names = Set(state.settings.routing.scenarios.map(\.name))
        if !names.contains(base) { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }
}

struct ScenarioTile: View {
    @Environment(AppState.self) private var state
    let scenario: RouteScenario
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: scenario.isCommon ? "pin" : "arrow.triangle.branch")
                .foregroundStyle(scenario.enabled ? state.accent : Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(scenario.displayName.isEmpty ? tr("Без названия") : scenario.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isActiveMode {
                Circle().fill(Color.green).frame(width: 8, height: 8)
                    .help(tr("Выбран в ядре сейчас"))
            }
        }
        .contentShape(Rectangle())
        .card(selected: selected, padding: 12)
        .opacity(scenario.enabled ? 1 : 0.6)
    }

    private var subtitle: String {
        let count = scenario.rules.filter(\.enabled).count
        let rules = "\(count) " + plural(count, "правило", "правила", "правил")
        if scenario.isCommon { return tr("Всегда · \(rules)") }
        return scenario.enabled ? tr("Режим · \(rules)") : tr("Выключен · \(rules)")
    }

    private var isActiveMode: Bool {
        !scenario.isCommon && state.isRunning && state.mode.lowercased() == scenario.name.lowercased()
    }
}

struct ScenarioEditor: View {
    @Environment(AppState.self) private var state
    @Binding var scenario: RouteScenario
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            toolbar

            fallbackRow

            rulesList
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
        .padding(.bottom, 20)
    }

    @ViewBuilder private var toolbar: some View {
        HStack(spacing: 12) {
            if scenario.isCommon {
                Text(scenario.displayName)
                    .font(.system(size: 15, weight: .semibold))
            } else {
                NameField(text: $scenario.name)
                Toggle(tr("Включён"), isOn: $scenario.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            Spacer()
            if !scenario.isCommon, state.isRunning, state.modeList.contains(where: { $0.lowercased() == scenario.name.lowercased() }) {
                Button(tr("Выбрать режим")) { Task { await state.setMode(scenario.name) } }
                    .disabled(state.mode.lowercased() == scenario.name.lowercased())
            }
            Button {
                var updated = scenario
                updated.rules.append(RouteRule())
                scenario = updated
            } label: {
                Label(tr("Правило"), systemImage: "plus")
            }
            if !scenario.isCommon {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .help(tr("Удалить сценарий"))
            }
        }
    }

    @ViewBuilder private var fallbackRow: some View {
        if !scenario.isCommon {
            HStack(spacing: 8) {
                Text(tr("Всё остальное в этом сценарии:"))
                    .foregroundStyle(.secondary)
                TargetPicker(target: $scenario.fallback, allowBlock: true)
                    .frame(width: 180)
            }
            .font(.system(size: 12))
        }
    }

    @ViewBuilder private var rulesList: some View {
        if scenario.rules.isEmpty {
            EmptyHint(icon: "list.bullet.rectangle", text: tr("Правил пока нет. Добавьте правило: что совпадает и куда направить."))
                .frame(minHeight: 160)
        } else {
            List {
                ForEach($scenario.rules) { $rule in
                    RuleRow(rule: $rule) {
                        scenario.rules.removeAll { $0.id == rule.id }
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
                .onMove { from, to in scenario.rules.move(fromOffsets: from, toOffset: to) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            Text(tr("Перетаскивайте правила, чтобы менять порядок. Значения перечисляйте через запятую; изменения применяются к ядру через секунду после правки."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Scenario name = clash_mode: committed on Return or when focus leaves, so typing does not re-apply per keystroke.
struct NameField: View {
    @Binding var text: String

    var body: some View {
        CommitField(placeholder: tr("Название сценария"), value: $text, show: { $0 }, parse: { typed in
            let clean = typed.trimmingCharacters(in: .whitespaces)
            return clean.isEmpty ? nil : clean      // a scenario without a name keeps the one it had
        })
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 14, weight: .semibold))
            .frame(width: 240)
    }
}

struct RuleRow: View {
    @Environment(AppState.self) private var state
    @Binding var rule: RouteRule
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: $rule.enabled)
                .toggleStyle(.checkbox)
                .labelsHidden()
            Picker("", selection: $rule.match) {
                ForEach(RouteMatch.allCases) { kind in Text(kind.title).tag(kind) }
            }
            .labelsHidden()
            .frame(width: 170)
            if rule.match == .ruleSet {
                RuleSetField(values: $rule.values)
            } else {
                CommitField(rule.match.placeholder, list: $rule.values)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }
            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
            TargetPicker(target: $rule.target, allowBlock: true)
                .frame(width: 170)
            Button(action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
        .opacity(rule.enabled ? 1 : 0.55)
    }
}

/// Rule-set tags come from a fixed list (profile + editor sources), so this is a multi-select menu.
struct RuleSetField: View {
    @Environment(AppState.self) private var state
    @Binding var values: [String]

    var body: some View {
        let known = knownTags
        Menu {
            if known.isEmpty {
                Text(tr("Нет наборов: добавьте их в карточке «Наборы правил»"))
            }
            ForEach(known, id: \.self) { tag in
                Button {
                    if values.contains(tag) { values.removeAll { $0 == tag } } else { values.append(tag) }
                } label: {
                    if values.contains(tag) { Label(tag, systemImage: "checkmark") } else { Text(tag) }
                }
            }
        } label: {
            Text(values.isEmpty ? tr("Выберите наборы…") : values.joined(separator: ", "))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(values.isEmpty ? Color.secondary : Color.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .menuStyle(.borderedButton)
    }

    private var knownTags: [String] {
        var tags = state.profileSnapshot.ruleSetTags
        for source in state.settings.routing.ruleSets where source.enabled && !tags.contains(source.tag) && !source.tag.isEmpty {
            tags.append(source.tag)
        }
        return tags
    }
}

struct TargetPicker: View {
    @Environment(AppState.self) private var state
    @Binding var target: RouteTarget
    let allowBlock: Bool

    var body: some View {
        Picker("", selection: $target) {
            Text(RouteTarget.proxy.title).tag(RouteTarget.proxy)
            Text(RouteTarget.direct.title).tag(RouteTarget.direct)
            if allowBlock { Text(RouteTarget.block.title).tag(RouteTarget.block) }
            let tags = state.profileSnapshot.routableTags
            if !tags.isEmpty {
                Divider()
                ForEach(tags, id: \.self) { tag in Text(tag).tag(RouteTarget.outbound(tag)) }
            }
            if case .outbound(let tag) = target, !tags.contains(tag) {
                Text(tr("\(tag) (нет в профиле)")).tag(target)
            }
        }
        .labelsHidden()
    }
}

/// Remote rule-sets the editor can reference beyond the profile's own.
struct RuleSetsCard: View {
    @Environment(AppState.self) private var state
    @Binding var ruleSets: [RuleSetSource]
    @State private var tag = ""
    @State private var url = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(icon: "shippingbox", title: tr("Наборы правил"))
            let profileTags = state.profileSnapshot.ruleSetTags
            if !profileTags.isEmpty {
                Text(tr("Из профиля: \(profileTags.joined(separator: ", "))"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            sources
            addForm
            Text(tr("Скачиваются ядром напрямую и обновляются раз в сутки."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .card(padding: 12)
    }

    @ViewBuilder private var sources: some View {
        ForEach($ruleSets) { $source in
            HStack(spacing: 6) {
                Toggle("", isOn: $source.enabled).toggleStyle(.checkbox).labelsHidden()
                VStack(alignment: .leading, spacing: 1) {
                    Text(source.tag).font(.system(size: 12, weight: .medium, design: .monospaced))
                    Text(source.url).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button { ruleSets.removeAll { $0.id == source.id } } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var addForm: some View {
        TextField(tr("тег, например geosite-ru"), text: $tag)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
        TextField(tr("URL .srs или .json"), text: $url)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
        HStack {
            Spacer()
            Button(tr("Добавить набор")) {
                let cleanTag = tag.trimmingCharacters(in: .whitespaces)
                let cleanURL = url.trimmingCharacters(in: .whitespaces)
                guard !cleanTag.isEmpty, URL(string: cleanURL)?.scheme != nil else { return }
                let format = cleanURL.lowercased().hasSuffix(".json") ? "source" : "binary"
                ruleSets.append(RuleSetSource(tag: cleanTag, url: cleanURL, format: format))
                tag = ""
                url = ""
            }
            .disabled(tag.trimmingCharacters(in: .whitespaces).isEmpty || URL(string: url)?.scheme == nil)
        }
    }
}

/// Addresses the TUN interface does not capture at all.
struct TunExclusionsCard: View {
    @Environment(AppState.self) private var state
    @Binding var exclude: TunExclusions
    @State private var rejected: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(icon: "arrow.triangle.turn.up.right.diamond", title: tr("Мимо TUN"))
            Text(tr("Эти адреса в режиме TUN не попадают в ядро вовсе: идут через сеть Mac, как без VPN. Правила и сценарии на них не действуют — даже «всё через прокси», — и в соединениях их не видно."))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(tr("Наборы правил"))
                .font(.system(size: 11, weight: .medium))
            RuleSetField(values: $exclude.ruleSets)
            Text(tr("Из набора берутся только диапазоны IP. Набор на целую страну — это десятки тысяч системных маршрутов."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(tr("Адреса и подсети"))
                .font(.system(size: 11, weight: .medium))
            // Only what parses is stored; the rest stays in the field, marked, for the user to fix.
            CommitField(placeholder: "192.168.0.0/16, 10.1.2.3", value: $exclude.addresses,
                        show: { $0.joined(separator: ", ") }, parse: { TunExclusions.parseAddresses($0).accepted },
                        axis: .vertical, keepsTypedText: true, onDraft: { rejected = TunExclusions.parseAddresses($0).rejected })
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            if !rejected.isEmpty {
                Text(tr("Не адрес и не подсеть: \(rejected.joined(separator: ", "))"))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .card(padding: 12)
    }

    private var status: String? {
        guard !exclude.isEmpty else { return nil }
        if !state.settings.manageInbounds { return tr("Не действует: приложение не управляет входящими (см. «Инструменты»).") }
        if !state.settings.tunEnabled { return tr("TUN сейчас выключен — исключения начнут действовать вместе с ним.") }
        return nil
    }
}

// MARK: - Profile rules

struct ProfileTile: View {
    @Environment(AppState.self) private var state
    let selected: Bool

    var body: some View {
        let rules = state.profileSnapshot.rules
        let routeCount = rules.filter { $0.role == .route }.count
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .foregroundStyle(Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Правила профиля"))
                    .font(.system(size: 13, weight: .semibold))
                Text(state.currentProfile == nil
                     ? tr("Профиль не выбран")
                     : tr("Из профиля · \(routeCount) \(plural(routeCount, "правило", "правила", "правил"))")
                       + (state.settings.routing.replaceProfileRules ? tr(" · заменяются") : ""))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .card(selected: selected, padding: 12)
    }
}

/// Read-only view of the profile's `route.rules` with the point where the editor's block is
/// inserted, plus import into the editor.
struct ProfileRulesView: View {
    @Environment(AppState.self) private var state
    private var rules: [ProfileRule] { state.profileSnapshot.rules }
    private var insertAt: Int { state.profileSnapshot.insertionIndex }
    private var final: String? { state.profileSnapshot.finalTag }

    private var replace: Binding<Bool> {
        Binding(get: { state.settings.routing.replaceProfileRules }, set: {
            var updated = state.settings.routing
            updated.replaceProfileRules = $0
            state.setRouting(updated)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Text(tr("Ядро получает правила профиля как есть. Блок редактора и правил приложений вставляется перед первым маршрутизирующим правилом профиля (отмечено ниже), поэтому редактор решает раньше профиля, а профиль подхватывает то, что не совпало. Импорт копирует в редактор правила с одним условием; правила с несколькими условиями, логические и действия lx остаются в профиле."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if rules.isEmpty {
                EmptyHint(icon: "doc.text", text: state.currentProfile == nil ? tr("Профиль не выбран.") : tr("В профиле нет правил маршрутизации."))
                    .frame(minHeight: 160)
            } else {
                rulesScroll
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
        .padding(.bottom, 20)
        // The file may have been edited outside the app since the page was last shown.
        .onAppear { state.refreshProfileSnapshot() }
    }

    @ViewBuilder private var header: some View {
        HStack(spacing: 12) {
            Text(tr("Правила профиля"))
                .font(.system(size: 15, weight: .semibold))
            if let name = state.currentProfile?.name {
                Text(name).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Toggle(tr("Заменять правилами редактора"), isOn: replace)
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(tr("Правила профиля, которые редактор умеет выражать, не передаются ядру — действуют только их копии в редакторе. Остальные правила профиля остаются."))
            Button {
                state.importProfileRules()
            } label: {
                Label(tr("Импортировать в редактор"), systemImage: "square.and.arrow.down")
            }
            .disabled(!rules.contains { $0.converted != nil })
        }
    }

    @ViewBuilder private var rulesScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(rules) { rule in
                    if rule.id == insertAt { InsertionMarker() }
                    ProfileRuleRow(rule: rule, replaced: state.settings.routing.replaceProfileRules && rule.converted != nil)
                }
                if insertAt >= rules.count { InsertionMarker() }
                if let final {
                    HStack(spacing: 8) {
                        Text("").frame(width: 24)
                        Text(tr("всё остальное (final)"))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Text("→ " + final)
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(.trailing, 6)
        }
    }
}

struct InsertionMarker: View {
    @Environment(AppState.self) private var state

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(state.accent.opacity(0.5)).frame(height: 1)
            Text(tr("здесь вставляются правила приложений и редактора"))
                .font(.system(size: 10))
                .foregroundStyle(state.accent)
                .fixedSize()
            Rectangle().fill(state.accent.opacity(0.5)).frame(height: 1)
        }
        .padding(.vertical, 2)
    }
}

struct ProfileRuleRow: View {
    @Environment(AppState.self) private var state
    let rule: ProfileRule
    let replaced: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(rule.id + 1)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 24, alignment: .trailing)
            Text(rule.conditions)
                .font(.system(size: 12, design: .monospaced))
                .strikethrough(replaced)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let mode = rule.mode {
                Text(mode)
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(state.accent.opacity(0.15)))
            }
            Text(rule.action)
                .font(.system(size: 12, weight: .medium))
                .strikethrough(replaced)
                .lineLimit(1)
            if replaced {
                Text(tr("заменено"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else if rule.role == .route, rule.converted == nil {
                Image(systemName: "lock")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .help(tr("В редакторе не выражается: остаётся в профиле как есть"))
            }
        }
        .opacity(rule.role == .service || replaced ? 0.6 : 1)
        .padding(.vertical, 2)
    }
}
