import SwiftUI
import AppKit
import LxPilotCore

struct ProfilesView: View {
    @Environment(AppState.self) private var state
    @State private var showingAdd = false
    @State private var updating: Set<UUID> = []

    private let columns = [GridItem(.adaptive(minimum: 300), spacing: 14, alignment: .top)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(tr("Профили")) {
                headerButtons
            }
            .pageHeaderInsets(bottom: 10)

            if state.profiles.isEmpty {
                EmptyHint(icon: "folder.badge.plus",
                          text: tr("Добавьте подписку по ссылке, вставьте ссылки vless://, импортируйте конфиг sing-box или конфиг AmneziaWG — файлом .conf или QR-кодом."))
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                        ForEach(state.profiles) { profile in
                            ProfileCard(profile: profile, isUpdating: updating.contains(profile.id)) {
                                Task { await update(profile) }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 90)
                }
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddProfileSheet()
                .environment(state)
        }
    }

    @ViewBuilder private var headerButtons: some View {
        Button {
            Task {
                for profile in state.profiles where profile.url != nil { await update(profile) }
            }
        } label: {
            Label(tr("Обновить все"), systemImage: "arrow.triangle.2.circlepath")
        }
        .disabled(!state.profiles.contains(where: { $0.url != nil }) || !updating.isEmpty)
        Button {
            showingAdd = true
        } label: {
            Label(tr("Добавить"), systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
    }

    @MainActor
    private func update(_ profile: Profile) async {
        updating.insert(profile.id)
        await state.updateProfile(profile)
        updating.remove(profile.id)
    }
}

struct ProfileCard: View {
    @Environment(AppState.self) private var state
    let profile: Profile
    let isUpdating: Bool
    let onUpdate: () -> Void

    var body: some View {
        let selected = state.settings.selectedProfileID == profile.id
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? state.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.name)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(profile.url ?? tr("Локальный профиль"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if isUpdating {
                    ProgressView().controlSize(.small)
                } else {
                    actionsMenu
                }
            }

            traffic

            facts
        }
        .card(selected: selected)
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await state.selectProfile(profile) }
        }
    }

    @ViewBuilder private var actionsMenu: some View {
        Menu {
            if profile.url != nil {
                Button(tr("Обновить"), action: onUpdate)
            }
            Button(tr("Открыть конфиг в редакторе")) {
                Desktop.open(profile.fileURL)
            }
            Button(tr("Показать в Finder")) {
                Desktop.revealInFinder(profile.fileURL)
            }
            Divider()
            Button(tr("Удалить"), role: .destructive) {
                state.deleteProfile(profile)
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    @ViewBuilder private var traffic: some View {
        if let total = profile.total, total > 0 {
            let used = (profile.upload ?? 0) + (profile.download ?? 0)
            ProgressView(value: min(Double(used) / Double(total), 1))
            Text(tr("\(formatBytes(used)) из \(formatBytes(total))"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var facts: some View {
        HStack(spacing: 12) {
            Label("\(profile.nodeCount)", systemImage: "server.rack")
            Label(profile.updatedAt.shown(date: .abbreviated, time: .shortened), systemImage: "clock")
            if let expire = profile.expire {
                Label(expire.shown(date: .abbreviated, time: .omitted), systemImage: "calendar")
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

struct AddProfileSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var url = ""
    @State private var text = ""
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Новый профиль"))
                .font(.system(size: 17, weight: .semibold))

            fields

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            buttons
        }
        .padding(22)
        .frame(width: 560)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter { $0.isFileURL }
            guard !files.isEmpty else { return false }
            load(files: files)
            return true
        }
    }

    @ViewBuilder private var fields: some View {
        TextField(tr("Название (необязательно)"), text: $name)
            .textFieldStyle(.roundedBorder)

        TextField(tr("URL подписки: https://…"), text: $url)
            .textFieldStyle(.roundedBorder)

        Text(tr("…или вставьте конфиг, узел или массив узлов sing-box (JSON), конфиг AmneziaWG / WireGuard (.conf), ссылку vpn:// из Amnezia либо ссылки vless:// / trojan:// / ss:// / hysteria2://, по одной в строке. QR-код читается с картинки: из файла, перетаскиванием или из буфера обмена (снимок области экрана — ⌃⇧⌘4)."))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        TextEditor(text: $text)
            .font(.system(size: 11, design: .monospaced))
            .frame(height: 170)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.15)))
            .disabled(!url.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            Button(tr("Из буфера обмена")) { paste() }
            Button(tr("Из файла или QR…")) { pickFile() }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            Button(tr("Отмена")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(tr("Добавить")) { add() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(working || (url.trimmingCharacters(in: .whitespaces).isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
    }

    private func paste() {
        switch Desktop.clipboard {
        case .files(let files):
            load(files: files)
        case .text(let pasted):
            let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
                url = trimmed
            } else {
                text = pasted
                url = ""
            }
            failure = nil
        case .image(let image):
            load(suggestedName: nil) { try ImportSource.text(fromImage: image) }
        case .nothing:
            failure = tr("В буфере обмена нет ни текста, ни картинки.")
        }
    }

    private func pickFile() {
        // Several pictures at once: the Amnezia app splits its export over a series of QR codes.
        let files = Desktop.pickFiles(message: tr("Конфиг sing-box (JSON), конфиг AmneziaWG / WireGuard (.conf) или картинка с QR-кодом"))
        if !files.isEmpty { load(files: files) }
    }

    private func load(files: [URL]) {
        let suggested = files.count == 1 ? files[0].deletingPathExtension().lastPathComponent : nil
        load(suggestedName: suggested) { try ImportSource.text(fromFiles: files) }
    }

    /// Reading a QR code takes a moment, so it stays off the main thread.
    private func load(suggestedName: String?, _ read: @escaping @Sendable () throws -> String) {
        working = true
        failure = nil
        Task { @MainActor in
            do {
                text = try await Task.detached(operation: read).value
                url = ""
                if name.isEmpty, let suggestedName { name = suggestedName }
            } catch {
                failure = error.localizedDescription
            }
            working = false
        }
    }

    private func add() {
        working = true
        failure = nil
        let urlValue = url.trimmingCharacters(in: .whitespaces)
        let nameValue = name
        let textValue = text
        Task { @MainActor in
            do {
                try await state.addProfile(name: nameValue, url: urlValue.isEmpty ? nil : urlValue, text: textValue)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
            working = false
        }
    }
}
