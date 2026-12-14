#if LXPILOT_PRIVATE
import SwiftUI
import LxPilotCore

struct VPNOnlyImportView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let local: VPNOnlyPolicy
    let accept: (VPNOnlyPolicy) -> Void
    @State private var access = LxWrtAccess()
    @State private var loading = false
    @State private var errorText: String?
    @State private var plan: VPNOnlyImport?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("Импорт из LxWrt"), systemImage: "square.and.arrow.down").font(.title2.bold())
            LxWrtAccessFields(access: $access).disabled(loading)
            HStack {
                Button(tr("Прочитать список")) { access.remember(); loading = true }
                    .disabled(loading || access.router == nil)
                if loading { ProgressView().controlSize(.small) }
            }
            if let errorText { Text(errorText).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if let plan { summary(plan) }
            HStack {
                Button(tr("Отмена")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(tr("Добавить в редактор")) {
                    if let plan { accept(plan.merged); dismiss() }
                }.disabled(plan?.additions.isEmpty != false || loading || state.vpnOnlyBusy)
            }
        }
        .padding(22).frame(width: 510)
        .onChange(of: access.sessionAccess) { reset() }
        .task(id: loading) { if loading { await read() } }
    }

    private func reset() {
        plan = nil
        errorText = nil
    }

    private func read() async {
        reset()
        defer { loading = false }
        do {
            guard let router = access.router else { return }
            let result = try await state.previewVPNOnly(router, token: access.token, local: local)
            if !Task.isCancelled { plan = result }
        } catch let status as VPNOnlyHome.Status {
            errorText = status.displayMessage
        } catch {
            errorText = tr("Список LxWrt повреждён или содержит неподдерживаемые правила.")
        }
    }

    private func summary(_ plan: VPNOnlyImport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("На роутере доменов — \(plan.incoming.domains.count), адресов и подсетей — \(plan.incoming.addresses.count)."))
            if plan.additions.isEmpty {
                Text(tr("Новых правил нет."))
            } else {
                Text(tr("Новые правила — \(plan.additions.count)")).fontWeight(.medium)
                ScrollView {
                    Text(plan.additions.joined(separator: "\n"))
                        .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 160)
                Text(tr("Более широкие правила включат вложенные. Проверьте результат в редакторе и нажмите «Сохранить список»."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif
