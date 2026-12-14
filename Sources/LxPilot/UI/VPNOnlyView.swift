#if LXPILOT_PRIVATE
import SwiftUI
import LxPilotCore

private struct PolicySheet: Identifiable {
    let id = UUID()
    let policy: VPNOnlyPolicy
}

struct VPNOnlyButton: View {
    @Environment(AppState.self) private var state
    @State private var draft: PolicySheet?

    var body: some View {
        Button {
            draft = state.readVPNOnly().map(PolicySheet.init)
        } label: {
            Label(tr("Только через VPN"), systemImage: "lock.shield")
        }
        .sheet(item: $draft) { item in
            VPNOnlyEditor(policy: item.policy).environment(state)
        }
    }
}

struct VPNOnlyEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var domains: String
    @State private var addresses: String
    @State private var preview = false
    @State private var home: HomeSheet?
    @State private var automatic = false
    @State private var importing: PolicySheet?
    private let original: VPNOnlyPolicy

    private enum HomeSheet: Int, Identifiable {
        case check, start
        var id: Int { rawValue }
    }

    init(policy: VPNOnlyPolicy) {
        original = policy
        _domains = State(initialValue: policy.domains.joined(separator: "\n"))
        _addresses = State(initialValue: policy.addresses.joined(separator: "\n"))
    }

    private func split(_ text: String) -> [String] {
        text.split { $0 == "," || $0.isWhitespace }.map(String.init)
    }

    private var draft: Result<VPNOnlyPolicy, Error> {
        Result { try VPNOnlyPolicy(domains: split(domains), addresses: split(addresses)) }
    }

    var body: some View {
        let result = draft
        let valid = try? result.get()
        VStack(alignment: .leading, spacing: 14) {
            header(valid)
            Text(tr("Сохраните список и остановите обычный VPN. При запуске служба с правами администратора подготовит временный раздел PF до остановки защиты."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            field(tr("Домены и поддомены"), "example.org", $domains)
            field(tr("Адреса и подсети"), "192.0.2.10, 2001:db8::/32", $addresses)
            if let valid {
                options(valid)
            } else if case .failure(let error) = result {
                Text(message(error)).foregroundStyle(.red).lineLimit(2)
            }
            controls(valid)
            Divider()
            HStack {
                Button(tr("Отмена")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(tr("Домашняя сеть LxWrt")) { home = .check }
                    .disabled(original.isEmpty || valid != original || state.vpnOnlyBusy)
                Spacer()
                Button(tr("Сохранить список")) {
                    if let valid, state.saveVPNOnly(valid, replacing: original) { dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(valid == nil || valid == original || state.vpnOnlyBusy || session != nil)
            }
        }
        .sheet(item: $home) { sheet in
            VPNOnlyHomeView(policy: original, starting: sheet == .start)
        }
        .onChange(of: valid) { automatic = false }
        .task {
            while !Task.isCancelled {
                let current = state.vpnOnlySession
                if current != session { automatic = false }
                session = current
                sessionAutomatic = current != nil && state.vpnOnlyAutomatic
                status = state.vpnOnlyStatus
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .padding(22).frame(width: 530)
    }

    @State private var session: String?
    @State private var sessionAutomatic = false
    @State private var status = ""

    private func options(_ valid: VPNOnlyPolicy) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if session == nil {
                Toggle(tr("Отключать локальный TUN дома с LxWrt"), isOn: $automatic)
                    .disabled(valid != original || valid.isEmpty || !valid.addresses.isEmpty || state.vpnOnlyBusy)
                if !valid.addresses.isEmpty {
                    Text(tr("Автопереход доступен только для списка доменов без IP и подсетей."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if sessionAutomatic {
                Label(tr("Автопереход с LxWrt"), systemImage: "house")
            }
            DisclosureGroup(tr("Правила PF при недоступном VPN"), isExpanded: $preview) {
                ScrollView {
                    Text((try? VPNOnlyPF.rules(valid, includeHome: session == nil ? automatic : sessionAutomatic)) ?? "")
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 95)
            }.disabled(valid.isEmpty)
        }
    }

    private func header(_ valid: VPNOnlyPolicy?) -> some View {
        HStack {
            Label(tr("Только через VPN"), systemImage: "lock.shield").font(.title2.bold())
            Spacer()
            Button(tr("Импорт из LxWrt")) { importing = valid.map(PolicySheet.init) }
                .disabled(valid == nil || state.vpnOnlyBusy || session != nil)
                .sheet(item: $importing) { item in
                    VPNOnlyImportView(local: item.policy) { merged in
                        domains = merged.domains.joined(separator: "\n")
                        addresses = merged.addresses.joined(separator: "\n")
                    }.environment(state)
                }
        }
    }

    private func controls(_ valid: VPNOnlyPolicy?) -> some View {
        HStack {
            Text(status).font(.callout)
            Spacer()
            if state.vpnOnlyBusy {
                ProgressView().controlSize(.small)
            } else if let session {
                Button(tr("Остановить защиту")) { Task { await state.stopVPNOnly(session) } }
            } else {
                Button(automatic ? tr("Настроить и включить…") : tr("Включить защиту")) {
                    if automatic { home = .start }
                    else { Task { await state.startVPNOnly(original) } }
                }.disabled(valid != original || original.isEmpty || state.isRunning || state.isBusy || state.currentProfile == nil)
            }
        }
    }

    private func field(_ title: String, _ example: String, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                Text(example).foregroundStyle(.secondary).font(.caption)
            }
            TextEditor(text: value).font(.system(.body, design: .monospaced))
                .disabled(session != nil || state.vpnOnlyBusy)
                .autocorrectionDisabled().frame(height: 90).padding(5)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                .accessibilityLabel(title)
        }
    }

    private func message(_ error: Error) -> String {
        switch error {
        case VPNOnlyError.invalidDomain(let text): return tr("Некорректный домен: \(text)")
        case VPNOnlyError.invalidAddress(let text): return tr("Не адрес и не подсеть: \(text)")
        case VPNOnlyError.conflict(let text): return tr("Пересечение со служебной сетью: \(text)")
        default: return error.localizedDescription
        }
    }
}
#endif
