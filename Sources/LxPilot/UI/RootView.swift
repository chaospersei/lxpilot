import SwiftUI
import LxPilotCore

// MARK: - Shared look (Liquid Glass: the window is a translucent material, the rail and the start
// button float as glass, cards are quieter material surfaces so glass is not stacked on glass)

/// The numbers the pages share. A size that appears in one place stays there; these are the ones
/// that have to agree across files.
enum Design {
    /// Corner radius of a card, and of anything that sits on the page like one.
    static let cardRadius: CGFloat = 18
    /// Banners across the top of a page.
    static let bannerRadius: CGFloat = 16
    /// Small selectable tiles inside a card.
    static let tileRadius: CGFloat = 12
    /// Distance from the edge of the page area to its content.
    static let pageInset: CGFloat = 20
    /// The window has no title bar and the content runs to its top edge; this much clears the
    /// traffic lights, which float over the top-left corner of the rail.
    static let headerTop: CGFloat = 42
}

extension View {
    /// Insets of the header on a page that does not scroll as a whole.
    func pageHeaderInsets(bottom: CGFloat) -> some View {
        padding(.horizontal, Design.pageInset)
            .padding(.top, Design.headerTop)
            .padding(.bottom, bottom)
    }
}

struct CardStyle: ViewModifier {
    @Environment(AppState.self) private var state
    var selected = false
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Design.cardRadius, style: .continuous)
        return content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(shape.fill(state.accent.opacity(selected ? 0.18 : 0.04)))
            .background(.thinMaterial, in: shape)
            .overlay(shape.stroke(selected ? state.accent.opacity(0.7) : Color.primary.opacity(0.08), lineWidth: 1))
    }
}

extension View {
    func card(selected: Bool = false, padding: CGFloat = 16) -> some View {
        modifier(CardStyle(selected: selected, padding: padding))
    }
}

struct CardTitle: View {
    @Environment(AppState.self) private var state
    let icon: String
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(state.accent)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 0)
        }
    }
}

struct PageHeader<Trailing: View>: View {
    let title: String
    let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 0)
            trailing
        }
        .padding(.top, 6)
    }
}

extension PageHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

struct EmptyHint: View {
    let icon: String
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

/// The blurred desktop behind the window. `.active` keeps the blur when the window is not key.
struct WindowMaterial: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

// MARK: - Notices

/// Errors and confirmations float over the top of the page instead of stopping the app with a
/// modal alert. An error stays until closed; it may have appeared while the window was hidden.
struct NoticeBanner: View {
    @Environment(AppState.self) private var state
    let notice: Notice

    var body: some View {
        let failed = notice.kind == .error
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(failed ? Color.red : Color.green)
                .padding(.top, 1)
            Text(notice.text)
                .font(.system(size: 12))
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                state.dismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(tr("Закрыть"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 640, alignment: .leading)
        // Material, not glass: the text of an error has to stay readable over any page.
        .background {
            let shape = RoundedRectangle(cornerRadius: Design.bannerRadius, style: .continuous)
            shape.fill(.regularMaterial)
                .overlay(shape.fill((failed ? Color.red : Color.green).opacity(0.12)))
                .overlay(shape.strokeBorder((failed ? Color.red : Color.green).opacity(0.35), lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        }
    }
}

// MARK: - Root

struct RootView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        HStack(spacing: 0) {
            NavigationRail()
                .padding(.leading, 10)
                .padding(.vertical, 10)
            ZStack(alignment: .bottomTrailing) {
                // Removing a sheet's presenter also dismisses nested forms and loses their drafts.
                if state.windowVisible || state.windowHasSheet {
                    pageContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if showsStartButton {
                    StartButton()
                        .padding(22)
                }
            }
            .overlay(alignment: .top) {
                if let notice = state.notice {
                    NoticeBanner(notice: notice)
                        .padding(.top, 12)
                        .padding(.horizontal, 20)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.3), value: state.notice)
        }
        .background(WindowMaterial().ignoresSafeArea())   // the only window background: opaque colour here kills the translucency
        .tint(state.accent)
        .frame(minWidth: 900, minHeight: 600)
        .ignoresSafeArea(.container, edges: .top)
    }

    private var showsStartButton: Bool {
        state.page == .dashboard || state.page == .proxies || state.page == .profiles
    }

    @ViewBuilder
    private var pageContent: some View {
        switch state.page {
        case .dashboard: DashboardView()
        case .proxies: ProxiesView()
        case .routes: RoutesView()
        case .apps: AppsView()
        case .networks: NetworksView()
        case .profiles: ProfilesView()
        case .connections: ConnectionsView()
        case .logs: LogsView()
        case .tools: ToolsView()
        }
    }
}

struct NavigationRail: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(spacing: 4) {   // nine pages: 4 pt gaps and 50 pt buttons keep the rail inside the 600 pt minimum window
            Image(nsImage: AppIcon.glyph(linked: true, size: 30))
                .renderingMode(.template)
                .foregroundStyle(state.accent)
                .padding(.top, WindowButtons.zoneHeight + 6)   // the traffic lights sit centred in the zone above
                .padding(.bottom, 14)
            ForEach(Page.allCases) { page in
                RailButton(page: page)
            }
            Spacer()
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .padding(.bottom, 18)
                .help(statusText)
        }
        .frame(width: 92)
        .frame(maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
    }

    private var statusColor: Color {
        switch state.coreState {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    private var statusText: String {
        switch state.coreState {
        case .running: return tr("Ядро работает")
        case .starting: return tr("Запуск…")
        case .stopping: return tr("Остановка…")
        case .failed: return tr("Сбой ядра")
        case .stopped: return tr("Ядро остановлено")
        }
    }
}

struct RailButton: View {
    @Environment(AppState.self) private var state
    let page: Page

    var body: some View {
        let selected = state.page == page
        Button {
            state.page = page
        } label: {
            VStack(spacing: 4) {
                Image(systemName: page.icon)
                    .font(.system(size: 17, weight: selected ? .semibold : .regular))
                    .frame(width: 56, height: 30)
                    .background(Capsule().fill(selected ? state.accent.opacity(0.22) : Color.clear))
                Text(page.title)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? state.accent : Color.secondary)
            .frame(width: 84, height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The floating start/stop button with the running timer.
struct StartButton: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Button {
            Task { await state.toggle() }
        } label: {
            HStack(spacing: 10) {
                if state.isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: state.isRunning ? "stop.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                }
                if state.isRunning, let started = state.startedAt {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(formatDuration(context.date.timeIntervalSince(started)))
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    }
                }
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, state.isRunning ? 18 : 20)
            .frame(height: 54)
            .frame(minWidth: 54)
            .glassEffect(.regular.tint(state.accent).interactive(), in: .capsule)
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(state.isBusy)
        .help(state.isRunning ? tr("Отключиться") : tr("Подключиться"))
        .animation(.easeInOut(duration: 0.2), value: state.isRunning)
    }
}
