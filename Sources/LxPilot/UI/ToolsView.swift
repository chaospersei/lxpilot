import SwiftUI
import AppKit
import ServiceManagement
import LxPilotCore

struct ToolsView: View {
    @Environment(AppState.self) private var state
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    private let portFormat = IntegerFormatStyle<Int>().grouping(.never)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(tr("Инструменты")) {
                if state.needsRestart {
                    Button {
                        Task { await state.restart() }
                    } label: {
                        Label(tr("Перезапустить ядро, чтобы применить"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .pageHeaderInsets(bottom: 4)

            Form {
                coreSection
                serviceSection
                networkSection
                appSection
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .task { await state.refreshServiceStatus() }
        }
    }

    // MARK: - Sections

    private var coreSection: some View {
        Section(tr("Ядро sing-box-lx")) {
            LabeledContent(tr("Версия")) {
                Text(state.coreVersion.isEmpty ? tr("не установлено") : state.coreVersion)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
            }
            Picker(tr("Канал обновлений ядра приложения"), selection: Bindable(state).settings.coreChannel) {
                Text(tr("Стабильный")).tag(CoreChannel.stable)
                Text(tr("Предварительный (RC)")).tag(CoreChannel.candidate)
            }
            .disabled(state.installing)
            LabeledContent(tr("Файл")) {
                HStack(spacing: 8) {
                    if state.installing { ProgressView().controlSize(.small) }
                    if !state.installStatus.isEmpty {
                        Text(state.installStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button(state.settings.coreChannel == .stable ? tr("Скачать последний релиз") : tr("Скачать RC")) {
                        Task { await state.installCore() }
                    }
                    .disabled(state.installing)
                    Button(tr("Выбрать файл…")) {
                        Task { await state.chooseCoreBinary() }
                    }
                    .disabled(state.installing)
                    Button {
                        Desktop.revealInFinder(Paths.binDir)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help(tr("Показать папку ядра"))
                }
            }
            Picker(tr("Движок"), selection: Bindable(state).settings.engine) {
                ForEach(Engine.allCases) { engine in
                    Text(engine.title).tag(engine)
                }
            }
            Picker(tr("Уровень логов"), selection: Bindable(state).settings.logLevel) {
                ForEach(["debug", "info", "warn", "error"], id: \.self) { level in
                    Text(level).tag(level)
                }
            }
            Text(tr("Релизы берутся с github.com/Leadaxe/sing-box-lx и сверяются с SHA256SUMS. Для XHTTP, AmneziaWG и lxd нужна именно сборка lx."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var serviceSection: some View {
        Section(tr("Системная служба (TUN без пароля)")) {
            LabeledContent(tr("Служба \(SystemService.label)")) {
                Text(state.serviceStatusTitle)
                    .foregroundStyle(state.serviceStatus == .running || state.serviceAnswers ? Color.green : Color.secondary)
            }
            if state.settings.servicePaired { serviceCoreRow }
            LabeledContent(tr("Сопряжение")) {
                Text(state.settings.servicePaired ? tr("есть · \(state.settings.serviceAddress)") : tr("нет"))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Toggle(tr("Подключаться через системную службу"), isOn: Binding(
                get: { state.settings.useSystemService },
                set: { value in Task { await state.setUseSystemService(value) } }))
                .disabled(!state.settings.servicePaired || state.serviceBusy)
            Toggle(tr("Оставлять VPN при выходе из приложения"), isOn: Bindable(state).settings.keepVPNOnQuit)
                .disabled(!state.settings.useSystemService)
            HStack(spacing: 10) {
                Button(state.serviceStatus.isInstalled ? tr("Переустановить службу…") : tr("Установить службу…")) {
                    Task { await state.installService() }
                }
                .disabled(state.serviceCoreIsNewer)
                .help(state.serviceCoreIsNewer ? tr("Ядро службы новее, чем в приложении: переустановка вернула бы старую версию. Сначала скачайте последний релиз ядра.") : "")
                Button(tr("Сопряжение заново…")) { Task { await state.pairService() } }
                    .disabled(!state.serviceStatus.isInstalled)
                Button(tr("Удалить службу…")) { Task { await state.uninstallService() } }
                    .disabled(!state.serviceStatus.isInstalled)
                if state.serviceBusy { ProgressView().controlSize(.small) }
            }
            .disabled(state.serviceBusy || state.isRunning || !state.coreInstalled)
            Text(tr("С включённым «Оставлять VPN» ядро и системный прокси переживают выход из LxPilot, а при следующем запуске приложение подхватывает работающее ядро без перезапуска. Ядро ставится как LaunchDaemon с правами root (\(SystemService.stateDir)); пароль нужен при установке и сопряжении, а своё ядро служба с версии 1.14.8-lx.52 обновляет без пароля. Приложение ходит к службе по mTLS своим сертификатом (папка service/). Служба общая с singbox-launcher: если она уже установлена, достаточно сопряжения."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// What the service runs and the button that has it update itself. Not gated on being
    /// disconnected like the buttons below: the updater restarts the service and checks that the
    /// core came back.
    @ViewBuilder private var serviceCoreRow: some View {
        LabeledContent(tr("Ядро службы")) {
            HStack(spacing: 8) {
                if !state.serviceUpdateLine.isEmpty {
                    Text(state.serviceUpdateLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if state.serviceBusy { ProgressView().controlSize(.small) }
                Text(state.serviceCoreVersion.isEmpty ? tr("служба не отвечает") : state.serviceCoreVersion)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(state.serviceCoreVersion.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                Button(tr("Обновить")) { Task { await state.updateServiceCore() } }
                    .disabled(!state.serviceCanUpdate || state.serviceBusy)
                    .help(tr("Служба сама скачивает последний релиз ядра, проверяет его и перезапускается; если новое ядро не поднялось, возвращает прежнее. VPN прерывается на время перезапуска."))
            }
        }
        if state.serviceAnswers, !state.serviceCanUpdate {
            Text(tr("Служба пока не умеет обновлять своё ядро: переустановите её один раз ядром 1.14.8-lx.52 или новее, дальше пароль для обновления не понадобится."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var networkSection: some View {
        Section(tr("Сеть")) {
            Toggle(tr("Управлять входящими (mixed / TUN) автоматически"), isOn: Bindable(state).settings.manageInbounds)
            Toggle(tr("Добавлять селектор узлов, если в профиле нет групп"), isOn: Binding(
                get: { state.settings.autoSelector },
                set: { value in Task { await state.setAutoSelector(value) } }))
            LabeledContent(tr("Порт mixed-прокси")) {
                TextField("", value: Bindable(state).settings.mixedPort, format: portFormat)
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
            }
            Toggle(tr("Разрешить подключения из локальной сети"), isOn: Bindable(state).settings.allowLAN)
            if state.usesNativeTun {
                LabeledContent(tr("Стек TUN"), value: tr("Автоматически (sing-tun)"))
            } else {
                Picker(tr("Стек TUN"), selection: Bindable(state).settings.tunStack) {
                    ForEach(["mixed", "system", "gvisor"], id: \.self) { stack in
                        Text(stack).tag(stack)
                    }
                }
            }
            LabeledContent(tr("Порт Clash API")) {
                TextField("", value: Bindable(state).settings.clashPort, format: portFormat)
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent(tr("Порт демона lxd")) {
                TextField("", value: Bindable(state).settings.lxdPort, format: portFormat)
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent(tr("URL проверки задержки")) {
                TextField("", text: Bindable(state).settings.testURL)
                    .frame(width: 320)
            }
            LabeledContent(tr("Исключения системного прокси")) {
                // Committed on Return or when focus leaves: every change of the settings is written to disk.
                CommitField("", list: Bindable(state).settings.bypassDomains)
                    .frame(width: 320)
            }
            LabeledContent(tr("Кэш DNS ядра")) {
                Button(tr("Очистить")) { Task { await state.flushDNSCache() } }
                    .disabled(!state.isRunning)
                    .help(tr("Ядро забывает сохранённые ответы DNS; при включённом TUN очищается и системный кэш."))
            }
            Text(tr("Clash API и lxd слушают только 127.0.0.1 и закрыты случайными секретами. Если автоуправление входящими выключено, inbounds берутся из профиля как есть."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var appSection: some View {
        Section(tr("Приложение")) {
            Toggle(tr("Подключаться при запуске"), isOn: Bindable(state).settings.autoConnect)
            Toggle(tr("Запускать при входе в систему"), isOn: Binding(
                get: { launchAtLogin },
                set: { value in setLaunchAtLogin(value) }))
            Toggle(tr("Поповер с графиком при наведении на значок"), isOn: Bindable(state).settings.hoverPopover)
            Toggle(tr("Показывать в поповере топ-5 соединений"), isOn: Bindable(state).settings.popoverConnections)
                .disabled(!state.settings.hoverPopover)
            Picker(tr("Сортировка соединений в поповере"), selection: Bindable(state).settings.popoverSort) {
                ForEach(PopoverSort.allCases) { Text($0.title).tag($0) }
            }
            .disabled(!state.settings.hoverPopover || !state.settings.popoverConnections)
            Picker(tr("Значок в строке меню"), selection: Bindable(state).settings.menuBarStyle) {
                ForEach(MenuBarStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            Picker(tr("Язык"), selection: Binding(get: { state.settings.language }, set: { state.setLanguage($0) })) {
                Text(tr("Как в системе")).tag(AppLanguage?.none)
                ForEach(AppLanguage.allCases) { language in
                    Text(language.nativeName).tag(AppLanguage?.some(language))
                }
            }
            Picker(tr("Тема"), selection: Bindable(state).settings.appearance) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            LabeledContent(tr("Акцентный цвет")) {
                HStack(spacing: 8) {
                    ForEach(AccentChoice.allCases) { choice in
                        Circle()
                            .fill(choice.color)
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(Color.primary, lineWidth: state.settings.accent == choice ? 2 : 0).padding(-3))
                            .onTapGesture { state.settings.accent = choice }
                    }
                }
            }
            LabeledContent(tr("Данные приложения")) {
                Button(tr("Открыть папку")) {
                    Desktop.open(Paths.appSupport)
                }
            }
            LabeledContent(AppInfo.version.map { "LxPilot \($0)" } ?? tr("LxPilot, сборка для разработки")) {
                Button(tr("О программе")) { AboutWindow.show() }
            }
        }
    }

    // MARK: - Helpers

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            state.showError(tr("Не удалось изменить автозапуск (работает только из собранного .app): \(error.localizedDescription)"))
        }
    }
}
