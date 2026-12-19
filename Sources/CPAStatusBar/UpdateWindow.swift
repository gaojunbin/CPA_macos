import AppKit
import CPAStatusCore
import SwiftUI

/// The dialog a manual update check runs in, from the check to the relaunch.
@MainActor
final class UpdateWindow: NSWindow, NSWindowDelegate {
    private weak var updates: AppUpdateController?

    init(updates: AppUpdateController) {
        self.updates = updates
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 160),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        isReleasedWhenClosed = false
        title = "软件更新"
        let host = NSHostingController(rootView: UpdatePromptView(updates: updates))
        host.sizingOptions = .standardBounds
        contentViewController = host
        delegate = self
        center()
    }

    func present() {
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        updates?.phase != .installing
    }

    func windowWillClose(_ notification: Notification) {
        updates?.promptDidClose()
    }
}

private struct UpdatePromptView: View {
    @ObservedObject var updates: AppUpdateController

    private var current: String { updates.currentVersion?.description ?? "开发版" }
    private var latest: String { updates.update?.version.description ?? "" }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var content: some View {
        switch updates.phase {
        case .idle:
            heading("软件更新")
            message(updates.status)
            buttons {
                Button("关闭") { updates.closePrompt() }.keyboardShortcut(.cancelAction)
                Button("检查更新") { updates.checkForUpdates() }.keyboardShortcut(.defaultAction)
            }
        case .checking:
            heading("正在检查更新…")
            ProgressView().progressViewStyle(.linear)
            buttons { cancelButton }
        case .upToDate:
            heading("CPA 已是最新版本")
            message("当前版本 \(current)。")
            buttons {
                Button("好") { updates.closePrompt() }.keyboardShortcut(.defaultAction)
            }
        case .available:
            heading("CPA \(latest) 可用")
            message("当前版本 \(current)。安装更新后 CPA 会自动重启。")
            if let notes = updates.update?.notes {
                ReleaseNotes(markdown: notes)
            }
            buttons {
                Button("稍后") { updates.closePrompt() }.keyboardShortcut(.cancelAction)
                Button("安装更新") { updates.install() }.keyboardShortcut(.defaultAction)
            }
        case .downloading:
            heading("正在下载 CPA \(latest)…")
            ProgressView().progressViewStyle(.linear)
            message("下载完成后会校验安装包。")
            buttons { cancelButton }
        case .installing:
            heading("正在安装 CPA \(latest)…")
            ProgressView().progressViewStyle(.linear)
            message("CPA 即将自动重启。")
        case .failed(let reason):
            heading("更新未完成")
            message(reason)
            HStack {
                Button("前往下载页") { updates.openReleases() }
                Spacer()
                Button("重试") { updates.checkForUpdates() }
                Button("好") { updates.closePrompt() }.keyboardShortcut(.defaultAction)
            }
            .padding(.top, 6)
        }
    }

    private var cancelButton: some View {
        Button("取消") { updates.closePrompt() }.keyboardShortcut(.cancelAction)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.headline)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack {
            Spacer()
            content()
        }
        .padding(.top, 6)
    }
}

/// GitHub release notes are Markdown. Headings render as bold lines; the rest keeps its line breaks.
private struct ReleaseNotes: View {
    let markdown: String

    var body: some View {
        ScrollView {
            Text(Self.render(markdown))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(10)
        }
        .frame(height: 150)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
    }

    static func render(_ markdown: String) -> AttributedString {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else { return String(line) }
            let title = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
            return title.isEmpty ? "" : "**\(title)**"
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: lines.joined(separator: "\n"), options: options)) ?? AttributedString(markdown)
    }
}

/// The main window's software update section.
struct SoftwareUpdateView: View {
    @ObservedObject var updates: AppUpdateController

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("CPA").font(.title3.weight(.semibold))
                        Text("版本 \(updates.currentVersion?.description ?? "开发版")")
                            .foregroundStyle(.secondary)
                        Text(updates.status)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("检查更新…") { updates.checkForUpdates() }
                }
                .padding(.vertical, 4)
            }
            Section {
                Toggle("自动检查并安装更新", isOn: $updates.automaticallyUpdates)
            } footer: {
                Text("每 6 小时检查一次。新版本会在后台下载并校验，在菜单栏面板和主面板都关闭后自动安装并重启 CPA。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Link(destination: AppUpdateClient.releasesURL) {
                    Label("在 GitHub 查看所有版本", systemImage: "arrow.up.right.square")
                }
            }
        }
        .formStyle(.grouped)
    }
}
