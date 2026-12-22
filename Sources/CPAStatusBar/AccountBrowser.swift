import AppKit
import CPAStatusCore
import SwiftUI

/// The same credential can appear under different names and sharing a filename is allowed.
struct AccountKey: Hashable {
    let provider: String
    let credential: String
    let index: String

    init(_ account: AccountQuota) {
        provider = account.auth.providerKey
        index = account.auth.authIndex
        // Config credentials get positional IDs, but v8 also provides a stable auth index.
        credential = account.configModels != nil && !index.isEmpty ? "" : account.id
    }
}

private extension AccountQuota {
    var browserKey: AccountKey { AccountKey(self) }

    var ringDescription: String {
        var identity = auth.displayName
        if let email = firstNonEmpty(auth.email), email != identity { identity += " · \(email)" }
        if let plan = effectivePlanType, overviewPlanName != nil { identity += "\n\(plan)" }
        if isDisabled { return identity + " · 已停用" }
        let status = errorMessage != nil ? " · 刷新失败" : isUnavailable ? " · 不可用" : ""
        guard let window = overviewWindow, let remaining = window.remainingPercent else {
            return identity + status + " · 暂无额度数据"
        }
        let pace = window.elapsedFraction(at: .now, observedAt: usage?.fetchedAt)
        let hint = pace == nil ? "" : "\n\(QuotaPaceMark.hint)"
        return "\(identity)\(status) · \(window.label)剩余 \(displayPercent(remaining))\(hint)"
    }
}

private func quotaTint(_ remaining: Double) -> Color {
    if remaining <= 15 { return .red }
    if remaining <= 35 { return .orange }
    return .teal
}

/// Keep the clock local to the marker so a minute tick never reloads the account or its models.
private struct QuotaPaceMark: View {
    static let hint = "灰色表示已用额度，黑线表示周期已过时间"
    let window: QuotaWindow
    let observedAt: Date?
    var ringWidth: CGFloat? = nil

    var body: some View {
        if window.period != nil, window.resetDate(observedAt: observedAt) != nil {
            TimelineView(.everyMinute) { _ in
                // The first scheduled date is the start of this minute. Use the actual opening time.
                if let elapsed = window.elapsedFraction(at: .now, observedAt: observedAt) {
                    GeometryReader { geometry in
                        let size = geometry.size
                        if let ringWidth {
                            tick(height: ringWidth)
                                .offset(y: (ringWidth - size.height) / 2)
                                .rotationEffect(.degrees(elapsed * 360))
                                .position(x: size.width / 2, y: size.height / 2)
                        } else {
                            let x = max(1, min(size.width - 1, size.width * elapsed))
                            tick(height: size.height).position(x: x, y: size.height / 2)
                        }
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func tick(height: CGFloat) -> some View {
        Capsule()
            .fill(.black)
            .frame(width: 2, height: height + 2)
            .background(Capsule().fill(.white.opacity(0.85)).padding(-0.75))
    }
}

struct QuotaBar: View {
    let window: QuotaWindow
    let observedAt: Date?

    var body: some View {
        if let remaining = window.remainingPercent {
            GeometryReader { geometry in
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .overlay(alignment: .trailing) {
                        Capsule()
                            .fill(window.isUsable == false ? Color.red : quotaTint(remaining))
                            .frame(width: geometry.size.width * max(0, min(1, remaining / 100)))
                    }
            }
            .frame(height: 6)
            .overlay { QuotaPaceMark(window: window, observedAt: observedAt) }
            .help(window.elapsedFraction(at: .now, observedAt: observedAt) == nil ? "" : QuotaPaceMark.hint)
        }
    }
}

private struct QuotaRing: View {
    let account: AccountQuota
    let size: CGFloat

    private var remaining: Double? {
        account.overviewWindow?.remainingPercent
    }

    private var value: String {
        guard let remaining else { return "—" }
        if remaining > 0 && remaining < 1 { return "<1%" }
        return "\(Int(remaining.rounded()))%"
    }

    var body: some View {
        let width = size * 0.095
        ZStack {
            Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: width)
            if let remaining, remaining > 0 {
                Circle()
                    .inset(by: width / 2)
                    .trim(from: 1 - remaining / 100, to: 1)
                    .stroke(quotaTint(remaining).gradient, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            if let window = account.overviewWindow {
                QuotaPaceMark(window: window, observedAt: account.usage?.fetchedAt, ringWidth: width)
            }
            Text(value)
                .font(.system(size: size * 0.235, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(remaining == nil ? .secondary : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, width)
        }
        .frame(width: size, height: size)
        .overlay(alignment: .topTrailing) {
            if account.isDisabled || account.isUnavailable || account.errorMessage != nil {
                Image(systemName: account.isDisabled ? "pause.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: size * 0.29))
                    .foregroundStyle(account.isDisabled ? Color.secondary : .orange, Color(nsColor: .windowBackgroundColor))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(account.ringDescription)
    }
}

struct QuotaOverview: View {
    let snapshot: PoolSnapshot
    let open: (String?, AccountQuota?) -> Void

    private struct GridLayout {
        let columnCount: Int
        let diameter: CGFloat
        let planHeight: CGFloat
        let planFont: Font

        init(_ snapshot: PoolSnapshot) {
            let compact = snapshot.providers.contains { $0.accounts.count > 12 }
            columnCount = compact ? 8 : 6
            diameter = compact ? 42 : 52
            planHeight = compact ? 14 : 18
            planFont = .system(size: compact ? 10.5 : 11.5, weight: .medium)
        }
    }

    private struct RingButton: View {
        let account: AccountQuota
        let layout: GridLayout
        let showPlan: Bool
        let action: () -> Void
        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                VStack(spacing: 0) {
                    QuotaRing(account: account, size: layout.diameter)
                    if showPlan {
                        let label = Text(verbatim: account.overviewPlanName ?? "未知")
                        ViewThatFits(in: .horizontal) {
                            label
                            label.fontWidth(.condensed).minimumScaleFactor(0.9)
                        }
                        .font(layout.planFont)
                        .foregroundStyle(.primary.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .allowsTightening(true)
                        .frame(height: layout.planHeight, alignment: .bottom)
                        .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .background {
                    if isHovered {
                        let shape = RoundedRectangle(cornerRadius: 9)
                        shape.fill(Color.accentColor.opacity(0.12))
                            .overlay(shape.strokeBorder(Color.accentColor.opacity(0.7)))
                            .padding(-2)
                    }
                }
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(account.ringDescription)
        }
    }

    /// The header and the all-accounts button stay fixed while the grid scrolls.
    static func preferredHeight(for snapshot: PoolSnapshot) -> CGFloat {
        let layout = GridLayout(snapshot)
        let gridHeight = snapshot.providers.reduce(CGFloat.zero) { height, pool in
            let rows = (pool.accounts.count + layout.columnCount - 1) / layout.columnCount
            let planHeight = pool.overviewPlanLabels == .perAccount ? layout.planHeight : 0
            return height + 32 + CGFloat(rows) * (layout.diameter + planHeight + 8)
        }
        return min(590, max(224, 116 + gridHeight))
    }

    var body: some View {
        let layout = GridLayout(snapshot)
        VStack(spacing: 10) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(snapshot.providers) { pool in
                        let plans = pool.overviewPlanLabels
                        VStack(alignment: .leading, spacing: 7) {
                            Button {
                                open(pool.id, nil)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(pool.provider.displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(1)
                                        .layoutPriority(1)
                                    if case let .shared(plan) = plans {
                                        Text("·  \(plan)")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 0)
                                    Text("\(pool.accounts.count)").monospacedDigit().fixedSize()
                                    Image(systemName: "chevron.right").font(.caption.bold())
                                }
                                .frame(height: 18)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("查看 \(pool.provider.displayName) 账号")

                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: layout.columnCount),
                                spacing: 8
                            ) {
                                ForEach(pool.accounts, id: \.browserKey) { account in
                                    RingButton(account: account, layout: layout, showPlan: plans == .perAccount) {
                                        open(nil, account)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
            }
            Button {
                open(nil, nil)
            } label: {
                Label("查看全部账号", systemImage: "arrow.up.right.square")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 24)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)
        }
    }
}

@MainActor
final class AccountDirectory: ObservableObject {
    @Published private(set) var snapshot: PoolSnapshot?
    @Published var provider: String?
    @Published var query = ""
    @Published var selection: AccountKey?
    /// The account the remove dialog asks about.
    @Published var removalCandidate: AccountQuota?
    /// The account whose credential file is being deleted on the server.
    @Published var removingID: String?
    @Published var removalError: String?

    /// Opens on a provider or an account and clears an earlier search.
    func show(provider: String?, account: AccountQuota?) {
        query = ""
        self.provider = provider
        selection = account?.browserKey
    }

    func update(_ snapshot: PoolSnapshot?) {
        if self.snapshot != snapshot { self.snapshot = snapshot }
        if let provider, snapshot?.providers.contains(where: { $0.id == provider }) != true {
            self.provider = nil
        }
    }

    /// Another service starts with an empty browser.
    func reset() {
        show(provider: nil, account: nil)
        snapshot = nil
        removalCandidate = nil
        removingID = nil
        removalError = nil
    }

    /// Shows the next account, else the previous one, in place of a removed account that is on screen.
    func moveSelection(awayFrom account: AccountQuota) {
        let groups = groups
        let key = account.browserKey
        guard selectedAccount(in: groups)?.browserKey == key else { return }
        let keys = groups.flatMap(\.accounts).map(\.browserKey)
        guard let index = keys.firstIndex(of: key) else { return }
        selection = index + 1 < keys.count ? keys[index + 1] : index > 0 ? keys[index - 1] : nil
    }

    struct Group: Identifiable {
        let provider: ProviderInfo
        let accounts: [AccountQuota]
        var id: String { provider.key }
    }

    var groups: [Group] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (snapshot?.providers ?? []).compactMap { pool in
            if let provider, provider != pool.id { return nil }
            let matches = pool.accounts.filter { account in
                if text.isEmpty { return true }
                let fields = [
                    pool.provider.displayName, account.auth.displayName, account.auth.name,
                    account.auth.email, account.auth.account, account.auth.accountID,
                    account.effectivePlanType, account.overviewPlanName
                ]
                return fields.contains { $0?.localizedCaseInsensitiveContains(text) == true }
            }
            return matches.isEmpty ? nil : Group(provider: pool.provider, accounts: matches)
        }
    }

    func selectedAccount(in groups: [Group]) -> AccountQuota? {
        account(for: selection, in: groups)
    }

    /// The account with the key when it is listed, else the first listed account.
    func account(for key: AccountKey?, in groups: [Group]) -> AccountQuota? {
        if let key {
            for group in groups where group.id == key.provider {
                if let account = group.accounts.first(where: { $0.browserKey == key }) {
                    return account
                }
            }
        }
        return groups.first?.accounts.first
    }
}

struct AccountBrowser: View {
    @ObservedObject var directory: AccountDirectory
    let settings: AppSettings
    let onRefresh: (AccountQuota) -> Void
    /// Deletes a confirmed account on the server.
    let onRemove: (AccountQuota) -> Void

    var body: some View {
        LocalState(directory.selection, commit: { directory.selection = $0 }) { selection in
            browser(selection)
        }
        .confirmationDialog(
            removalTitle,
            isPresented: isPresent(\.removalCandidate),
            titleVisibility: .visible,
            presenting: directory.removalCandidate
        ) { account in
            Button("移除", role: .destructive) { onRemove(account) }
            Button("取消", role: .cancel) {}
        } message: { account in
            Text("将从服务器删除凭证文件“\(account.auth.name)”，CLIProxyAPI 将不再使用这个账号。此操作无法撤销，如需恢复请重新添加账号。")
        }
        .alert("无法移除账号", isPresented: isPresent(\.removalError), presenting: directory.removalError) { _ in
            Button("好") {}
        } message: { message in
            Text(message)
        }
        .onDisappear {
            // The dialogs close with the browser, for example when a resync empties the list.
            if directory.removalCandidate != nil { directory.removalCandidate = nil }
            if directory.removalError != nil { directory.removalError = nil }
        }
    }

    /// The list and the detail follow one selection, so a clicked account shows with its highlight.
    private func browser(_ selection: Binding<AccountKey?>) -> some View {
        let groups = directory.groups
        let account = directory.account(for: selection.wrappedValue, in: groups)
        let shown = Binding<AccountKey?>(
            get: { account?.browserKey },
            set: { if let key = $0 { selection.wrappedValue = key } }
        )
        return HStack(spacing: 0) {
            VStack(spacing: 10) {
                TextField("搜索账号或套餐", text: $directory.query)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .padding(.horizontal, 12)
                Picker("服务商", selection: $directory.provider) {
                    Text("全部服务商").tag(String?.none)
                    ForEach(directory.snapshot?.providers ?? []) { pool in
                        Text(pool.provider.displayName).tag(Optional(pool.id))
                    }
                }
                .labelsHidden()
                .padding(.horizontal, 12)
                sidebar(groups, selection: shown, selected: account?.browserKey)
            }
            .padding(.top, 14)
            .frame(width: 244)
            .background(.thinMaterial)
            Divider()
            if let account {
                AccountDetailPanel(
                    account: account,
                    settings: settings,
                    removingID: directory.removingID,
                    onRefresh: onRefresh,
                    onRemove: { directory.removalCandidate = $0 }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Label("没有匹配的账号", systemImage: "person.crop.circle.badge.questionmark")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var removalTitle: String {
        directory.removalCandidate.map { "移除账号“\($0.auth.displayName)”？" } ?? "移除账号？"
    }

    /// Presents while the value is set and clears it when the dialog closes.
    private func isPresent<Value>(_ keyPath: ReferenceWritableKeyPath<AccountDirectory, Value?>) -> Binding<Bool> {
        Binding(
            get: { directory[keyPath: keyPath] != nil },
            set: { if !$0, directory[keyPath: keyPath] != nil { directory[keyPath: keyPath] = nil } }
        )
    }

    private func sidebar(
        _ groups: [AccountDirectory.Group],
        selection: Binding<AccountKey?>,
        selected: AccountKey?
    ) -> some View {
        ScrollViewReader { reader in
            List(selection: selection) {
                ForEach(groups) { group in
                    Section("\(group.provider.displayName) · \(group.accounts.count)") {
                        ForEach(group.accounts, id: \.browserKey) { account in
                            HStack(spacing: 10) {
                                QuotaRing(account: account, size: 37)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(account.auth.displayName)
                                        .font(.body.weight(.medium))
                                    Text(account.effectivePlanType ?? account.auth.email ?? account.auth.name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .lineLimit(1)
                                .truncationMode(.middle)
                            }
                            .padding(.vertical, 4)
                            .tag(account.browserKey)
                            .help(account.ringDescription)
                            .contextMenu {
                                if account.isRemovable {
                                    Button("移除账号…", role: .destructive) { directory.removalCandidate = account }
                                        .disabled(directory.removingID != nil)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 49)
            .task(id: selected) {
                // Wait for the list to lay out before navigating to an off-screen account.
                await Task.yield()
                guard let selected, !Task.isCancelled else { return }
                reader.scrollTo(selected)
            }
        }
    }
}

/// Reuse the native detail cards, model inspection and copy actions in the main window.
private struct AccountDetailPanel: NSViewControllerRepresentable {
    let account: AccountQuota
    let settings: AppSettings
    let removingID: String?
    let onRefresh: (AccountQuota) -> Void
    let onRemove: (AccountQuota) -> Void

    func makeNSViewController(context: Context) -> PanelViewController {
        let panel = PanelViewController()
        panel.state.screen = .detail
        panel.state.settings = settings
        panel.onAccountRefresh = onRefresh
        panel.onAccountRemove = onRemove
        return panel
    }

    func updateNSViewController(_ panel: PanelViewController, context: Context) {
        guard panel.state.detailAccount?.auth == account.auth else {
            // Another account shows at once; it has no scroll position to keep.
            panel.showAccount(account, removingID: removingID)
            return
        }
        // Rebuilding the same account lays the detail out to keep its scroll position, which AppKit
        // does not allow while SwiftUI updates the panel inside a layout pass.
        let account = account
        let removingID = removingID
        DispatchQueue.main.async { [weak panel] in
            panel?.showAccount(account, removingID: removingID)
        }
    }

    static func dismantleNSViewController(_ panel: PanelViewController, coordinator: ()) {
        panel.cancelDetailLoad()
    }
}
