import AppKit
import Combine
import CPAStatusCore
import SwiftUI

/// The main window: accounts, account login, models, routing, API keys, services and updates.
@MainActor
final class MainWindow: NSWindow {
    private var titleObservation: AnyCancellable?

    init(model: MainModel) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        isReleasedWhenClosed = false
        let host = NSHostingController(rootView: MainView(model: model))
        host.sizingOptions = .minSize
        contentViewController = host
        setContentSize(NSSize(width: 1080, height: 680))
        center()
        setFrameAutosaveName("CPAMainWindow")
        titleObservation = model.$selectedID.combineLatest(model.$profiles).sink { [weak self] id, profiles in
            let name = profiles.first { $0.id == id }?.name
            MainActor.assumeIsolated { self?.title = name.map { "CPA · \($0)" } ?? "CPA" }
        }
    }

    func present() {
        if isMiniaturized { deminiaturize(nil) }
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct MainView: View {
    @ObservedObject var model: MainModel

    var body: some View {
        // The sidebar and the content follow one section, so a clicked section shows with its highlight.
        LocalState(model, \.section) { section in
            HStack(spacing: 0) {
                MainSidebar(model: model, directory: model.directory, updates: model.updates, selection: section)
                    .frame(width: 220)
                Divider()
                content(section.wrappedValue)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 980, minHeight: 540)
    }

    @ViewBuilder
    private func content(_ section: MainSection) -> some View {
        switch section {
        case .services:
            ServicesView(model: model)
        case .updates:
            SoftwareUpdateView(updates: model.updates)
        case .accounts:
            if model.settings.isConfigured {
                AccountsSection(model: model, directory: model.directory)
                    .id(model.serviceGeneration)
            } else {
                UnconfiguredPlaceholder(model: model)
            }
        case .addAccount, .models, .routing, .apiKeys:
            if model.settings.isConfigured, let screen = section.panelScreen {
                PanelSection(model: model, screen: screen)
                    .id("\(screen)-\(model.serviceGeneration)")
                    .frame(maxWidth: 760)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            } else {
                UnconfiguredPlaceholder(model: model)
            }
        }
    }
}

private struct MainSidebar: View {
    @ObservedObject var model: MainModel
    @ObservedObject var directory: AccountDirectory
    @ObservedObject var updates: AppUpdateController
    @Binding var selection: MainSection

    var body: some View {
        List(selection: Binding<MainSection?>(get: { selection }, set: select)) {
            Section("当前服务") {
                ForEach(MainSection.serviceSections) { row($0) }
            }
            Section("通用") {
                ForEach(MainSection.appSections) { row($0) }
            }
        }
        .listStyle(.sidebar)
        // The header sits on the sidebar's own background.
        .safeAreaInset(edge: .top, spacing: 0) {
            ServiceHeader(model: model, directory: directory)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)
        }
    }

    /// The list reports a click while SwiftUI updates it, and a section chosen then could stay off screen
    /// until the next event, so the section changes once the update is over.
    private func select(_ section: MainSection?) {
        guard let section else { return }
        let selection = $selection
        DispatchQueue.main.async { selection.wrappedValue = section }
    }

    private func row(_ section: MainSection) -> some View {
        Label(section.title, systemImage: section.symbol)
            .badge(section == .updates && updates.update != nil ? Text("新版本") : nil)
            .tag(section)
    }
}

/// The service switcher and the sync status of the current service.
private struct ServiceHeader: View {
    @ObservedObject var model: MainModel
    @ObservedObject var directory: AccountDirectory

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                switcher
                Spacer(minLength: 4)
                if model.isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        model.onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("刷新额度")
                    .disabled(!model.settings.isConfigured)
                }
            }
            .frame(height: 22)
            Text(status)
                .font(.caption)
                .foregroundStyle(model.errorMessage == nil ? Color.secondary : Color.red)
                .lineLimit(2)
                .help(model.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var switcher: some View {
        if model.profiles.isEmpty {
            Text("CPA").font(.headline)
        } else {
            Menu {
                ForEach(model.profiles) { profile in
                    Toggle(profile.name, isOn: Binding(
                        get: { profile.id == model.selectedID },
                        set: { if $0 { model.onSelectProfile(profile.id) } }
                    ))
                }
                Divider()
                Button("管理服务…") { model.section = .services }
            } label: {
                Text(model.selectedProfile?.name ?? "选择服务").font(.headline)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .help("切换服务")
        }
    }

    private var status: String {
        guard model.settings.isConfigured else { return "尚未配置服务" }
        if model.isLoading { return "正在刷新…" }
        if let error = model.errorMessage { return "刷新失败：\(error)" }
        guard let snapshot = directory.snapshot else { return "尚未刷新" }
        let time = snapshot.fetchedAt.formatted(date: .omitted, time: .shortened)
        return "\(snapshot.summary.totalAccounts) 个账号 · \(time) 更新"
    }
}

private struct AccountsSection: View {
    @ObservedObject var model: MainModel
    @ObservedObject var directory: AccountDirectory

    var body: some View {
        if let snapshot = directory.snapshot {
            if snapshot.accounts.isEmpty {
                Placeholder(symbol: "tray", title: "暂无账号", detail: "当前服务还没有账号，可以通过 OAuth 登录添加。") {
                    Button("添加账号…") { model.section = .addAccount }
                }
            } else {
                let settings = model.settings
                AccountBrowser(
                    directory: directory,
                    settings: settings,
                    onRefresh: { model.onAccountRefreshed($0, settings) },
                    onRemove: { model.remove($0) }
                )
            }
        } else if model.isLoading {
            ProgressView("正在同步额度…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.errorMessage {
            Placeholder(symbol: "exclamationmark.triangle", title: "无法同步额度", detail: error) {
                Button("重试") { model.onRefresh() }
            }
        } else {
            Placeholder(symbol: "arrow.triangle.2.circlepath", title: "尚未同步额度", detail: "刷新后即可查看当前服务的账号。") {
                Button("刷新") { model.onRefresh() }
            }
        }
    }
}

private struct UnconfiguredPlaceholder: View {
    @ObservedObject var model: MainModel

    var body: some View {
        Placeholder(
            symbol: "server.rack",
            title: "尚未配置服务",
            detail: "添加 CLIProxyAPI 服务的地址和管理密钥后，即可查看账号额度、添加账号和管理模型。"
        ) {
            Button("添加服务…") { model.section = .services }
                .buttonStyle(.borderedProminent)
        }
    }
}

private struct Placeholder<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.title3.weight(.semibold))
            Text(detail)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .textSelection(.enabled)
            actions.padding(.top, 6)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shows a panel screen inside the window. The model keeps the panel while the window is open.
private struct PanelSection: NSViewControllerRepresentable {
    let model: MainModel
    let screen: PanelScreen

    func makeNSViewController(context: Context) -> PanelViewController {
        model.panel(for: screen)
    }

    func updateNSViewController(_ panel: PanelViewController, context: Context) {}
}
