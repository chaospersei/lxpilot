#if LXPILOT_PRIVATE
import SwiftUI
import LxPilotCore

struct VPNOnlyHomeView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let policy: VPNOnlyPolicy
    var starting = false
    @State private var access = LxWrtAccess()
    @State private var checking = false
    @State private var status: VPNOnlyHome.Status?
    @State private var dnsAccess: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(starting ? tr("Автопереход с LxWrt") : tr("Домашняя сеть LxWrt"), systemImage: "house")
                .font(.title2.bold())
            if starting {
                Text(tr("Дома LxWrt защищает домены, а локальный TUN выключается. Если роутер недоступен или токен не даёт доступа к DNS, действует дорожный режим."))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(tr("Проверка сравнивает сохранённый список с защитой роутера. Настройки сети не меняются."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            LxWrtAccessFields(access: $access, starting: starting).disabled(checking)
            if starting {
                Label(tr("После смены сети пакеты к старому FakeIP могут попасть в чужую сеть. Приложения со своим DNS могут обойти защиту."),
                      systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status { Text(status.displayMessage).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            if dnsAccess == false {
                Text(tr("Для автоперехода создайте в LxWrt токен с доступом к DNS."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            controls
        }
        .padding(22).frame(width: starting ? 550 : 510)
        .onChange(of: access.sessionAccess) { reset() }
        .task(id: checking) {
            if checking, let router = access.router {
                await state.observeHome(router, token: access.token, policy: policy) {
                    status = $0
                    dnsAccess = $1
                }
                if !Task.isCancelled { checking = false }
            }
        }
    }

    private var controls: some View {
        HStack {
            Button(starting ? tr("Отмена") : tr("Закрыть")) { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            Button(checking ? tr("Завершить проверку") : tr("Проверять сеть")) {
                checking.toggle()
                if checking { access.remember(); reset() }
            }.disabled(!checking && access.router == nil)
            if starting {
                Button(tr("Включить защиту")) {
                    guard let home = access.sessionAccess else { return }
                    access.remember()
                    checking = false
                    dismiss()
                    Task { [state, policy] in await state.startVPNOnly(policy, home: home) }
                }.disabled(access.sessionAccess == nil || state.vpnOnlyBusy || state.isBusy || state.isRunning ||
                           state.currentProfile == nil || !policy.addresses.isEmpty || policy.isEmpty)
            }
        }
    }

    private func reset() {
        status = nil
        dnsAccess = nil
    }
}

struct LxWrtAccessFields: View {
    @Binding var access: LxWrtAccess
    var starting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(tr("IPv4 домашнего шлюза"), text: $access.gateway)
                Text(tr("Порт HTTPS"))
                TextField("8443", text: $access.port).frame(width: 72)
            }
            TextField(tr("SHA-256 сертификата панели"), text: $access.fingerprint)
            SecureField(tr("Токен LxPilot"), text: $access.token)
            if starting {
                Text(tr("Для автоперехода создайте в LxWrt токен с доступом к DNS."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if access.isSaved {
                    Label(tr("Доступ сохранён"), systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else {
                    Button(tr("Сохранить доступ")) { access.remember() }
                        .disabled(access.sessionAccess == nil)
                }
                Spacer()
                if access.canForget {
                    Button(tr("Забыть на этом Mac")) { access.forget() }
                }
            }
            if let error = access.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            Text(tr("При использовании данные сохраняются на этом Mac. Токен хранится без шифрования."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .autocorrectionDisabled()
        .onAppear { access.restore() }
    }
}

extension VPNOnlyHome.Status {
    var displayMessage: String {
        switch self {
        case .away: tr("Домашний шлюз не подтверждён.")
        case .unreachable: tr("Панель недоступна или сертификат не совпал.")
        case .timedOut: tr("Время ожидания LxWrt истекло. Проверьте доступ к локальной сети и повторите попытку.")
        case .unauthorized: tr("Токен LxPilot недействителен или отозван.")
        case .unsupportedAPI: tr("Обновите LxWrt до версии с поддержкой API LxPilot.")
        case .invalid: tr("Не удалось проверить ответ LxWrt.")
        case .inactive: tr("LxWrt не подтвердил работу защиты и TUN.")
        case .dnsMissing: tr("LxWrt не подтвердил DNS и FakeIP.")
        case .missing(let target): tr("Нет защиты на роутере для \(target)")
        case .verifying: tr("Ожидаем повторного подтверждения.")
        case .matches(let revision): tr("Список покрыт политикой LxWrt. Ревизия \(revision)")
        }
    }
}
#endif
