import AppKit
import CPAStatusCore

/// Checks GitHub for new releases. A manual check runs in one dialog from the check to the relaunch.
/// Automatic updates download in the background and install once CPA is idle.
@MainActor
final class AppUpdateController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available
        case downloading
        case installing
        case failed(String)
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var status = "尚未检查更新"
    /// The newest release found by the last check.
    @Published private(set) var update: AppUpdate?
    @Published var automaticallyUpdates: Bool {
        didSet {
            defaults.set(automaticallyUpdates, forKey: Self.automaticKey)
            if let pending { status = readyStatus(pending.version) }
            if automaticallyUpdates { tick() }
        }
    }
    let currentVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        .flatMap(AppVersion.init)
    var canRestart: () -> Bool = { true }

    var isBusy: Bool {
        [.checking, .downloading, .installing].contains(phase)
    }

    private static let automaticKey = "automaticallyUpdatesCPA"
    private static let lastAttemptKey = "lastCPAUpdateAttempt"
    private static let checkInterval: TimeInterval = 6 * 60 * 60
    private let defaults: UserDefaults
    private let client = AppUpdateClient()
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var taskID = 0
    private var pending: (directory: URL, version: AppVersion)?
    private var prompt: UpdateWindow?
    /// "稍后" keeps an automatic installation from restarting CPA right after the dialog closes.
    private var postponedUntil = Date.distantPast

    /// While the dialog is open, results wait for the user instead of installing silently.
    private var isPrompting: Bool { prompt?.isVisible == true }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Self.automaticKey: true])
        automaticallyUpdates = defaults.bool(forKey: Self.automaticKey)
    }

    func start() {
        acknowledgeLaunch()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func stop() {
        timer?.invalidate()
        task?.cancel()
        if phase != .installing, let pending { try? FileManager.default.removeItem(at: pending.directory) }
    }

    /// Opens the dialog and checks, unless a check, download, or installation is already running.
    /// A task the dialog cancelled may still be unpacking; it no longer counts as running.
    func checkForUpdates() {
        showPrompt()
        guard phase != .installing else { return }
        if let task, !task.isCancelled { return }
        if pending != nil {
            phase = .available
        } else {
            check()
        }
    }

    /// Installs the release the dialog offers, downloading it first when needed, then relaunches.
    func install() {
        guard phase == .available, let update else { return }
        if pending?.version == update.version {
            installPending()
        } else {
            download(update, thenInstall: true)
        }
    }

    func closePrompt() {
        prompt?.close()
    }

    func openReleases() {
        NSWorkspace.shared.open(AppUpdateClient.releasesURL)
        closePrompt()
    }

    /// Closing the dialog stops the check or download it shows; background updates resume on the next check.
    /// Declining an available update postpones its automatic installation by one check interval.
    func promptDidClose() {
        prompt = nil
        switch phase {
        case .checking, .downloading: task?.cancel()
        case .installing: break
        case .available:
            postponedUntil = Date().addingTimeInterval(Self.checkInterval)
            phase = .idle
        default: phase = .idle
        }
    }

    private func showPrompt() {
        if prompt == nil { prompt = UpdateWindow(updates: self) }
        prompt?.present()
    }

    private func tick() {
        if pending != nil {
            installWhenIdle()
            return
        }
        guard automaticallyUpdates, task == nil else { return }
        let lastAttempt = defaults.object(forKey: Self.lastAttemptKey) as? Date ?? .distantPast
        if Date().timeIntervalSince(lastAttempt) >= Self.checkInterval { check() }
    }

    /// Installs a downloaded update only with automatic updates on, nothing open, and no postponement.
    private func installWhenIdle() {
        guard pending != nil, automaticallyUpdates, !isPrompting, Date() >= postponedUntil, canRestart() else { return }
        installPending()
    }

    private func readyStatus(_ version: AppVersion) -> String {
        automaticallyUpdates
            ? "\(version.description) 已下载，将在菜单栏面板和主面板关闭后自动安装"
            : "\(version.description) 已下载，点击“检查更新…”即可安装"
    }

    private func check() {
        guard let currentVersion else {
            fail("源码运行不支持自动更新，请使用已安装的 CPA.app。")
            return
        }
        defaults.set(Date(), forKey: Self.lastAttemptKey)
        phase = .checking
        status = "正在检查更新…"
        run { [weak self] in
            guard let self else { return }
            let found = try await self.client.check(currentVersion: currentVersion)
            try Task.checkCancellation()
            guard let update = found else {
                self.update = nil
                self.status = "当前已是最新版本 \(currentVersion.description)"
                self.phase = self.isPrompting ? .upToDate : .idle
                return
            }
            self.update = update
            guard (try? AppUpdateInstaller.validateLocation(Bundle.main.bundleURL)) != nil else {
                self.fail("发现新版本 \(update.version.description)，但 CPA 当前所在位置无法自动替换。请把 CPA 移到“应用程序”文件夹后重试，或前往 GitHub 下载。")
                return
            }
            self.status = "发现新版本 \(update.version.description)"
            if self.isPrompting {
                self.phase = .available
            } else if self.automaticallyUpdates {
                self.download(update, thenInstall: false)
            } else {
                self.phase = .idle
            }
        }
    }

    /// Downloads, verifies, and stages the release beside the installed application.
    private func download(_ update: AppUpdate, thenInstall: Bool) {
        let current = Bundle.main.bundleURL
        phase = .downloading
        status = "正在下载 \(update.version.description)…"
        run { [weak self] in
            guard let self else { return }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-download-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let archive = temporary.appendingPathComponent("update.zip")
            try await self.client.download(update, to: archive)
            let directory = try await Task.detached {
                let app = try AppUpdateInstaller.unpack(archive: archive, into: temporary.appendingPathComponent("expanded"))
                try AppUpdateInstaller.validateApplication(app, current: current, version: update.version)
                return try AppUpdateInstaller.stage(app, beside: current)
            }.value
            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: directory)
                throw CancellationError()
            }
            if let previous = self.pending { try? FileManager.default.removeItem(at: previous.directory) }
            self.pending = (directory, update.version)
            self.status = self.readyStatus(update.version)
            if thenInstall {
                self.installPending()
            } else if self.isPrompting {
                self.phase = .available
            } else {
                self.phase = .idle
                self.installWhenIdle()
            }
        }
    }

    /// Runs one update step at a time and reports failures in the dialog or the status line.
    /// Only the latest task reports: a check that hands over to a download must not clear the
    /// download's task, and a cancelled download that is still unpacking must not reset a newer check.
    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        taskID += 1
        let id = taskID
        task = Task { [weak self] in
            do {
                try await operation()
            } catch {
                guard let self, self.taskID == id else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    self.status = "更新已取消"
                    self.phase = .idle
                } else {
                    self.fail(error.localizedDescription)
                }
            }
            if self?.taskID == id { self?.task = nil }
        }
    }

    private func installPending() {
        guard let pending, phase != .installing else { return }
        phase = .installing
        status = "正在安装并重启…"
        Task {
            do {
                let process = Process()
                process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CPAUpdateInstaller")
                process.arguments = [String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
                                     pending.directory.path, pending.version.description]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                let ready = pending.directory.appendingPathComponent("ready")
                for _ in 0..<300 {
                    if FileManager.default.fileExists(atPath: ready.path) { break }
                    guard process.isRunning else { throw AppUpdateError.installerFailed }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard process.isRunning, FileManager.default.fileExists(atPath: ready.path) else {
                    if process.isRunning { process.terminate() }
                    throw AppUpdateError.installerFailed
                }
                NSApp.terminate(nil)
            } catch {
                self.pending = nil
                try? FileManager.default.removeItem(at: pending.directory)
                self.fail("安装失败，当前版本保持不变。\(error.localizedDescription)")
            }
        }
    }

    /// Background failures only update the status line; the dialog shows them when it is open.
    private func fail(_ message: String) {
        status = message
        phase = isPrompting ? .failed(message) : .idle
    }

    private func acknowledgeLaunch() {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--cpa-update-receipt"), args.indices.contains(index + 1) {
            let receipt = URL(fileURLWithPath: args[index + 1]).standardizedFileURL
            let directory = receipt.deletingLastPathComponent()
            if receipt.lastPathComponent == "launched", directory.lastPathComponent.hasPrefix(".cpa-update-"),
               directory.deletingLastPathComponent() == Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL {
                try? Data().write(to: receipt)
            }
        }
        if args.contains("--cpa-update-failed") {
            defaults.set(Date(), forKey: Self.lastAttemptKey)
            showPrompt()
            fail("更新失败，已恢复旧版本。可重新检查更新，或从 GitHub 下载安装。")
        }
    }
}
