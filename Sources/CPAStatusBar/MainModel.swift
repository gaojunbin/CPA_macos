import CPAStatusCore
import Foundation

/// The main window's sections. The menu bar panel only shows quota; everything else lives here.
enum MainSection: String, CaseIterable, Identifiable {
    case accounts
    case addAccount
    case models
    case routing
    case apiKeys
    case services
    case updates

    static let serviceSections: [MainSection] = [.accounts, .addAccount, .models, .routing, .apiKeys]
    static let appSections: [MainSection] = [.services, .updates]

    var id: Self { self }

    var title: String {
        switch self {
        case .accounts: return "账号"
        case .addAccount: return "添加账号"
        case .models: return "模型列表"
        case .routing: return "上游模型路由"
        case .apiKeys: return "API 密钥"
        case .services: return "服务"
        case .updates: return "软件更新"
        }
    }

    var symbol: String {
        switch self {
        case .accounts: return "person.2"
        case .addAccount: return "person.badge.plus"
        case .models: return "square.stack.3d.up"
        case .routing: return "arrow.triangle.branch"
        case .apiKeys: return "key.horizontal"
        case .services: return "server.rack"
        case .updates: return "arrow.down.circle"
        }
    }

    /// The panel screen that renders this section inside the window.
    var panelScreen: PanelScreen? {
        switch self {
        case .addAccount: return .addAccount
        case .models: return .models
        case .routing: return .routing
        case .apiKeys: return .apiKeys
        case .accounts, .services, .updates: return nil
        }
    }
}

/// State the app delegate shares with the main window. It outlives the window, so reopening
/// the window shows the current service immediately.
@MainActor
final class MainModel: ObservableObject {
    @Published var section = MainSection.accounts
    @Published private(set) var profiles: [ServiceProfile] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var settings = AppSettings(baseURL: "", managementKey: "")
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    /// Changes when the window must drop views that belong to the previous service.
    @Published private(set) var serviceGeneration = 0
    let directory = AccountDirectory()
    let updates: AppUpdateController

    var onRefresh: () -> Void = {}
    var onSelectProfile: (UUID) -> Void = { _ in }
    /// Returns a message for the service editor when the draft cannot be saved.
    var onSaveProfile: (ServiceDraft) -> String? = { _ in nil }
    var onDeleteProfile: (UUID) -> Void = { _ in }
    /// Receives an account refreshed in the account browser with the connection it used.
    var onAccountRefreshed: (AccountQuota, AppSettings) -> Void = { _, _ in }

    private var panels: [PanelScreen: PanelViewController] = [:]

    init(updates: AppUpdateController) {
        self.updates = updates
    }

    var selectedProfile: ServiceProfile? {
        profiles.first { $0.id == selectedID }
    }

    func sync(profiles: [ServiceProfile], selectedID: UUID?, settings: AppSettings) {
        if self.profiles != profiles { self.profiles = profiles }
        if self.selectedID != selectedID { self.selectedID = selectedID }
        guard self.settings != settings else { return }
        self.settings = settings
        resetPanels()
        directory.reset()
        serviceGeneration += 1
    }

    func sync(snapshot: PoolSnapshot?, isLoading: Bool, errorMessage: String?) {
        directory.update(snapshot)
        if self.isLoading != isLoading { self.isLoading = isLoading }
        if self.errorMessage != errorMessage { self.errorMessage = errorMessage }
    }

    /// Panels keep their state while the window is open, so an OAuth login continues
    /// when the user switches to another section and back.
    func panel(for screen: PanelScreen) -> PanelViewController {
        if let panel = panels[screen] { return panel }
        let panel = PanelViewController()
        panel.state.screen = screen
        panel.state.settings = settings
        panel.onRefresh = { [weak self] in self?.onRefresh() }
        panel.open(screen)
        panels[screen] = panel
        return panel
    }

    func resetPanels() {
        panels.values.forEach { $0.close() }
        panels = [:]
    }
}
