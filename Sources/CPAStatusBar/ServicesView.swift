import CPAStatusCore
import SwiftUI

/// Form values collected by the service editor and handed back to the app delegate to persist.
struct ServiceDraft {
    var id: UUID?
    var name: String
    var baseURL: String
    var managementKey: String
    var refreshIntervalSeconds: TimeInterval
}

/// The main window's service list. Each service keeps its own endpoint, key and refresh interval.
struct ServicesView: View {
    @ObservedObject var model: MainModel
    @State private var editing: ServiceEditor.Target?

    var body: some View {
        Form {
            Section {
                if model.profiles.isEmpty {
                    Text("还没有服务。添加 CLIProxyAPI 服务的地址和管理密钥后，CPA 会定时同步账号额度。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.profiles) { profile in
                    row(profile)
                }
                Button {
                    editing = .new
                } label: {
                    Label("添加服务…", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            } header: {
                Text("服务")
            } footer: {
                Text("每个服务的管理密钥单独保存在钥匙串中。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { target in
            ServiceEditor(target: target, save: model.onSaveProfile, delete: model.onDeleteProfile)
        }
    }

    private func row(_ profile: ServiceProfile) -> some View {
        let isCurrent = profile.id == model.selectedID
        return HStack(spacing: 10) {
            Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).fontWeight(.medium)
                Text("\(profile.displayHost) · 至少隔 \(minutes(profile)) 分钟自动刷新")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer()
            if isCurrent {
                Text("当前").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
            } else {
                Button("设为当前") { model.onSelectProfile(profile.id) }
            }
            Button("编辑…") { editing = .edit(profile) }
        }
        .padding(.vertical, 2)
    }

    private func minutes(_ profile: ServiceProfile) -> Int {
        max(1, Int((profile.refreshIntervalSeconds / 60).rounded()))
    }
}

private struct ServiceEditor: View {
    enum Target: Identifiable {
        case new
        case edit(ServiceProfile)

        var id: String {
            switch self {
            case .new: return "new"
            case .edit(let profile): return profile.id.uuidString
            }
        }

        var profile: ServiceProfile? {
            if case .edit(let profile) = self { return profile }
            return nil
        }
    }

    let target: Target
    let save: (ServiceDraft) -> String?
    let delete: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var baseURL: String
    @State private var managementKey = ""
    @State private var minutes: String
    @State private var error: String?
    @State private var confirmingDelete = false

    init(target: Target, save: @escaping (ServiceDraft) -> String?, delete: @escaping (UUID) -> Void) {
        self.target = target
        self.save = save
        self.delete = delete
        let profile = target.profile
        _name = State(initialValue: profile?.name ?? "")
        _baseURL = State(initialValue: profile?.baseURL ?? "")
        _minutes = State(initialValue: String(max(1, Int(((profile?.refreshIntervalSeconds ?? 300) / 60).rounded()))))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(target.profile == nil ? "添加服务" : "编辑服务").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("名称").gridColumnAlignment(.trailing)
                    TextField("名称", text: $name, prompt: Text("例如：美国号池")).labelsHidden()
                }
                GridRow {
                    Text("服务器地址")
                    TextField("服务器地址", text: $baseURL, prompt: Text("https://your-vps.example.com")).labelsHidden()
                }
                GridRow {
                    Text("管理密钥")
                    SecureField("管理密钥", text: $managementKey, prompt: Text(target.profile == nil ? "必填" : "留空保持当前密钥"))
                        .labelsHidden()
                }
                GridRow {
                    Text("自动刷新")
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("自动刷新", text: $minutes)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 56)
                            Stepper("自动刷新", value: stepperMinutes, in: 1...1440)
                                .labelsHidden()
                            Text("分钟")
                        }
                        Text("打开菜单栏面板时，距上次刷新超过这个时间才会自动刷新。刷新按钮随时可用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let profile = target.profile {
                    Button("删除服务…", role: .destructive) { confirmingDelete = true }
                        .confirmationDialog("删除服务“\(profile.name)”？", isPresented: $confirmingDelete) {
                            Button("删除", role: .destructive) {
                                delete(profile.id)
                                dismiss()
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("该服务保存在钥匙串中的管理密钥也会一并删除。")
                        }
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { submit() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var stepperMinutes: Binding<Int> {
        Binding(
            get: { Int(minutes.trimmingCharacters(in: .whitespaces)) ?? 5 },
            set: { minutes = String($0) }
        )
    }

    private func submit() {
        guard let value = Int(minutes.trimmingCharacters(in: .whitespaces)), (1...1440).contains(value) else {
            error = "自动刷新间隔请填写 1–1440 分钟"
            return
        }
        let draft = ServiceDraft(
            id: target.profile?.id,
            name: name,
            baseURL: baseURL,
            managementKey: managementKey,
            refreshIntervalSeconds: TimeInterval(value * 60)
        )
        if let message = save(draft) {
            error = message
        } else {
            dismiss()
        }
    }
}
