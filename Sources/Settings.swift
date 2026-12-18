import AppKit
import SwiftUI

final class ModelDraft: ObservableObject, Identifiable {
    let id: UUID
    let provider: ModelProvider
    @Published var address: String { didSet { if address != oldValue { resetStatus() } } }
    @Published var key = "" { didSet { if key != oldValue { resetStatus() } } }
    @Published var busy = false
    @Published var status = ""
    @Published private(set) var verified = false
    private let store: ModelStore

    init(store: ModelStore, provider: ModelProvider, config: ModelConfig? = nil) {
        self.store = store
        self.provider = provider
        id = config?.id ?? UUID()
        address = config?.url.absoluteString ?? provider.defaultAddress
        if let config {
            do {
                key = try store.keys.read(config.id)
                verified = true
            } catch { status = error.localizedDescription }
        }
    }

    private func resetStatus() {
        verified = false
        status = ""
    }

    @MainActor func verify(session: URLSession = .shared) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        verified = false
        do {
            var api = try ChatAPI(address, key: key, provider: provider)
            api.session = session
            guard provider == .custom || !api.key.isEmpty else { throw SidebarError("请输入 API Key。") }
            status = "正在验证 API…"
            let models = try await api.models()
            guard !models.isEmpty else { throw SidebarError("服务未返回模型列表，请检查 API 地址和模型访问权限。") }
            try store.save(ModelConfig(id: id, url: api.address, models: models, provider: provider), key: api.key)
            verified = true
            status = ""
        } catch { status = error.localizedDescription }
    }
}

private struct DraftView: View {
    @ObservedObject var draft: ModelDraft
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextField("API 基础地址或完整对话端点", text: $draft.address)
                .accessibilityLabel("服务地址")
            SecureField("API Key", text: $draft.key)
            HStack {
                Button("验证并保存") { Task { await draft.verify() } }
                Button("删除", action: remove)
                if draft.busy { ProgressView().controlSize(.small) }
            }
            if draft.verified { Text("✅ 验证通过").font(.callout) }
            if !draft.status.isEmpty { Text(draft.status).font(.callout).textSelection(.enabled) }
        }.disabled(draft.busy)
    }
}

private final class SettingsState: ObservableObject {
    let store: ModelStore
    @Published var drafts: [ModelDraft]
    @Published var tab = 0
    @Published var expanded = Set(ModelProvider.allCases)

    init(store: ModelStore) {
        self.store = store
        drafts = ModelProvider.allCases.flatMap { provider -> [ModelDraft] in
            let saved = store.configs.filter { $0.provider == provider }
            if saved.isEmpty { return [ModelDraft(store: store, provider: provider)] }
            return saved.map { ModelDraft(store: store, provider: provider, config: $0) }
        }
    }

}

enum SidebarAppearance {
    static let transparencyKey = "sidebarTransparency"
    static let defaultTransparency = 0.30
}

private struct SettingsView: View {
    @AppStorage(SidebarAppearance.transparencyKey) private var transparency = SidebarAppearance.defaultTransparency
    @ObservedObject var state: SettingsState

    private var transparencyPercent: Binding<Int> {
        Binding(
            get: { Int((transparency * 100).rounded()) },
            set: { transparency = Double(min(100, max(0, $0))) / 100 }
        )
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                ForEach(Array(["通用", "模型"].enumerated()), id: \.offset) { index, title in
                    let selected = state.tab == index
                    Button { state.tab = index } label: {
                        Text(title)
                            .fontWeight(selected ? .semibold : .regular)
                            .foregroundColor(selected ? Color.accentColor : .primary)
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Rectangle().fill(Color.accentColor).frame(height: 2)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            tabContent.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.padding().frame(minWidth: 440, minHeight: 320)
    }

    @ViewBuilder private var tabContent: some View {
        if state.tab == 0 {
            VStack(alignment: .trailing) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("侧边栏透明度").fontWeight(.medium)
                            Spacer()
                            HStack(spacing: 4) {
                                TextField("", value: transparencyPercent, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .multilineTextAlignment(.trailing)
                                    .monospacedDigit()
                                    .frame(width: 48)
                                    .accessibilityLabel("侧边栏透明度百分比")
                                Text("%").foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                        }
                        Slider(value: $transparency, in: 0...1, step: 0.01) { Text("侧边栏透明度") }
                            .labelsHidden()
                            .controlSize(.large)
                        HStack {
                            Text("0%")
                            Spacer()
                            Text("100%")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    }
                    .padding(8)
                }
                Spacer()
                HStack {
                    Text("[杭州易问科技](https://ewen.ltd/)版权所有（V1.0 2026.12）")
                    Spacer()
                    Button("重启", action: restart)
                    Button("退出") { NSApp.terminate(nil) }
                }
            }
            .padding()
        } else {
            VStack(alignment: .leading) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(ModelProvider.allCases, id: \.self) { provider in
                            DisclosureGroup(provider.title, isExpanded: Binding(
                                get: { state.expanded.contains(provider) },
                                set: { open in
                                    if open { state.expanded.insert(provider) } else { state.expanded.remove(provider) }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(state.drafts.filter { $0.provider == provider }) { draft in
                                        DraftView(draft: draft) {
                                            do {
                                                try state.store.delete(draft.id)
                                                state.drafts.removeAll { $0.id == draft.id }
                                            } catch { draft.status = error.localizedDescription }
                                        }
                                        Divider()
                                    }
                                    Button("添加配置") {
                                        state.drafts.append(ModelDraft(store: state.store, provider: provider))
                                    }
                                }.padding(.vertical, 6)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
            }.padding()
        }
    }

    private func restart() {
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait until the app releases its global shortcut before opening a fresh instance.
        launcher.arguments = ["-c", """
            while /bin/kill -0 "$1" 2>/dev/null; do
                /bin/sleep 0.1
            done
            exec /usr/bin/open -n "$2"
            """, "sidebar-restart", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        do {
            try launcher.run()
            NSApp.terminate(nil)
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法重启 AI-Sidebar"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

final class SettingsWindow {
    private let window: NSWindow

    init(store: ModelStore) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 780),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "设置"
        window.contentView = NSHostingView(rootView: SettingsView(state: SettingsState(store: store)))
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
