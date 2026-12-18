import Foundation
import Security
import Combine

enum ModelProvider: String, Codable, CaseIterable {
    case openAI, anthropic, xAI, deepSeek, qwen, doubao, kimi, custom

    var title: String {
        switch self {
        case .openAI: return "ChatGPT"
        case .anthropic: return "Claude"
        case .xAI: return "Grok"
        case .deepSeek: return "DeepSeek"
        case .qwen: return "QWen"
        case .doubao: return "Doubao"
        case .kimi: return "Kimi"
        case .custom: return "自定义"
        }
    }

    var defaultAddress: String {
        switch self {
        case .openAI: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .xAI: return "https://api.x.ai/v1"
        case .deepSeek: return "https://api.deepseek.com/v1"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .kimi: return "https://api.moonshot.cn/v1"
        case .custom: return ""
        }
    }
}

struct ModelSelection: Hashable {
    let configID: UUID
    let model: String
}

struct ModelConfig: Codable, Identifiable, Equatable {
    let id: UUID
    let url: URL
    let models: [String]
    let provider: ModelProvider

    init(id: UUID, url: URL, models: [String], provider: ModelProvider = .custom) {
        self.id = id
        self.url = url
        self.models = models
        self.provider = provider
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        url = try fields.decode(URL.self, forKey: .url)
        if let catalog = try fields.decodeIfPresent([String].self, forKey: .models) {
            models = catalog
        } else {
            enum LegacyKey: CodingKey { case model }
            let legacy = try decoder.container(keyedBy: LegacyKey.self)
            models = [try legacy.decode(String.self, forKey: .model)]
        }
        provider = try fields.decodeIfPresent(ModelProvider.self, forKey: .provider) ?? .custom
    }
}

struct Message: Codable, Equatable {
    let role: String
    let content: String
}

struct SidebarError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ChatAPI {
    let address: URL
    let endpoint: URL
    private let modelsURL: URL
    private let anthropic: Bool
    let key: String
    var session = URLSession.shared

    init(_ address: String, key: String, provider: ModelProvider = .custom) throws {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(parts.scheme?.lowercased()), parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.fragment == nil, let url = parts.url else {
            throw SidebarError("请输入有效的 HTTP 或 HTTPS 服务地址。")
        }
        let base = url.standardized
        self.address = url
        let path = base.pathComponents.filter { $0 != "/" }
        let completions = path.suffix(2) == ["chat", "completions"]
        anthropic = provider == .anthropic && !completions
        let messages = anthropic && path.last == "messages"
        let root: URL
        if completions {
            root = base.deletingLastPathComponent().deletingLastPathComponent()
        } else if messages {
            root = base.deletingLastPathComponent()
        } else {
            root = base
        }
        endpoint = completions || messages ? base : root.appendingPathComponent(anthropic ? "messages" : "chat/completions")
        modelsURL = root.appendingPathComponent("models")
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func request(_ url: URL, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(body == nil ? "application/json" : "text/event-stream, application/json", forHTTPHeaderField: "Accept")
        if anthropic {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    private func check(_ status: Int, _ data: Data) throws {
        guard !(200..<300).contains(status) else { return }
        struct Failure: Decodable { struct Detail: Decodable { let message: String }; let error: Detail }
        var detail = (try? JSONDecoder().decode(Failure.self, from: data).error.message)
            ?? HTTPURLResponse.localizedString(forStatusCode: status)
        if !key.isEmpty { detail = detail.replacingOccurrences(of: key, with: "••••") }
        throw SidebarError("HTTP \(status) · \(detail)")
    }

    func models() async throws -> [String] {
        struct Page: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]
            let has_more: Bool?
            let last_id: String?
        }
        var ids = Set<String>()
        var cursors = Set<String>()
        var url = modelsURL
        while true {
            let (data, response) = try await session.data(for: request(url))
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw SidebarError("服务返回了无效响应。") }
            if url == modelsURL, [404, 405, 501].contains(status) { return [] }
            try check(status, data)
            guard let page = try? JSONDecoder().decode(Page.self, from: data) else {
                if url == modelsURL { return [] }
                throw SidebarError("无法读取下一页模型列表。")
            }
            ids.formUnion(page.data.map(\.id).filter { !$0.isEmpty })
            guard anthropic, page.has_more == true else { return ids.sorted() }
            guard let cursor = page.last_id, !cursor.isEmpty, cursors.insert(cursor).inserted,
                  var parts = URLComponents(url: modelsURL, resolvingAgainstBaseURL: false) else {
                throw SidebarError("无法读取下一页模型列表。")
            }
            var query = (parts.queryItems ?? []).filter { $0.name != "after_id" }
            query.append(URLQueryItem(name: "after_id", value: cursor))
            parts.queryItems = query
            guard let next = parts.url else { throw SidebarError("无效的模型列表地址。") }
            url = next
        }
    }

    func reply(model: String, messages: [Message], onText: @MainActor (String) -> Void) async throws -> String {
        struct Body: Encodable { let model: String; let messages: [Message]; let max_tokens: Int?; let stream = true }
        struct Response: Decodable {
            struct Choice: Decodable { struct Text: Decodable { let content: String }; let message: Text }
            let choices: [Choice]
        }
        let body = try JSONEncoder().encode(Body(model: model, messages: messages, max_tokens: anthropic ? 1024 : nil))
        let (bytes, response) = try await session.bytes(for: request(endpoint, body: body))
        guard let http = response as? HTTPURLResponse else { throw SidebarError("服务返回了无效响应。") }
        if (200..<300).contains(http.statusCode), http.mimeType == "text/event-stream" {
            struct Event: Decodable {
                struct Delta: Decodable { let content: String?; let text: String?; let type: String? }
                struct Choice: Decodable { let delta: Delta?; let index: Int?; let finish_reason: String? }
                let choices: [Choice]?
                let type: String?
                let delta: Delta?
                let content_block: Delta?
                let error: Detail?
                struct Detail: Decodable { let message: String? }
            }
            var answer = ""
            var finished = false
            for try await line in bytes.lines where line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload.isEmpty { continue }
                if payload == "[DONE]" { finished = true; break }
                let event = try JSONDecoder().decode(Event.self, from: Data(payload.utf8))
                if let error = event.error {
                    let detail = error.message ?? "服务中断了回复。"
                    throw SidebarError(key.isEmpty ? detail : detail.replacingOccurrences(of: key, with: "••••"))
                }
                if event.type == "message_stop" { finished = true; break }
                let choice = event.choices?.first { ($0.index ?? 0) == 0 }
                if choice?.finish_reason != nil { finished = true }
                var text = choice?.delta?.content
                if event.delta?.type == "text_delta" { text = event.delta?.text }
                if event.content_block?.type == "text" { text = event.content_block?.text }
                if let text, !text.isEmpty {
                    answer += text
                    await onText(text)
                }
            }
            guard finished else { throw SidebarError("回复传输中断，请重试。") }
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SidebarError("响应缺少文本回复。")
            }
            return answer
        }
        var data = Data()
        for try await byte in bytes { data.append(byte) }
        try check(http.statusCode, data)
        if anthropic {
            struct Reply: Decodable {
                struct Block: Decodable { let type: String; let text: String? }
                let content: [Block]
            }
            let blocks = try JSONDecoder().decode(Reply.self, from: data).content
            let answer = blocks.filter { $0.type == "text" }.compactMap(\.text).joined()
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SidebarError("响应缺少文本回复。")
            }
            return answer
        }
        guard let answer = try? JSONDecoder().decode(Response.self, from: data).choices.first?.message.content,
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SidebarError("响应缺少回复内容（choices[0].message.content）。")
        }
        return answer
    }
}

protocol ModelCredentials {
    func read(_ id: UUID) throws -> String
    func save(_ key: String, for id: UUID) throws
    func delete(_ id: UUID) throws
}

struct CredentialStore: ModelCredentials {
    private let service = "local.mark.conversation-sidebar.api-key"
    private let defaults: UserDefaults

    // The login keychain uses the macOS file-based Keychain API.
    private static let interactionStatus = SecKeychainSetUserInteractionAllowed(false)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func accountPreference(_ id: UUID) -> String { "credentialAccount." + id.uuidString }

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: defaults.string(forKey: accountPreference(id)) ?? id.uuidString]
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
        throw SidebarError("钥匙串错误 · " + detail)
    }

    func read(_ id: UUID) throws -> String {
        try check(Self.interactionStatus)
        var lookup = query(id)
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecInteractionNotAllowed || status == errSecAuthFailed || status == errSecItemNotFound {
            throw SidebarError("无法读取已保存的 API Key。请确认登录钥匙串已解锁，或在设置中重新输入 API Key 并点击“验证并保存”。")
        }
        try check(status)
        guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw SidebarError("无法读取 API Key。")
        }
        return key
    }

    func save(_ key: String, for id: UUID) throws {
        try check(Self.interactionStatus)
        var lookup = query(id)
        let value = [kSecValueData as String: Data(key.utf8)]
        var probe = lookup
        probe[kSecReturnData as String] = true
        var existing: CFTypeRef?
        var status = SecItemCopyMatching(probe as CFDictionary, &existing)
        if status == errSecSuccess {
            if existing as? Data == Data(key.utf8) { return }
            status = SecItemUpdate(lookup as CFDictionary, value as CFDictionary)
        }
        if status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            // An older build may own the existing item. Store the supplied key
            // under a fresh account and switch only after the add succeeds.
            let account = UUID().uuidString
            lookup[kSecAttrAccount as String] = account
            try check(SecItemAdd(lookup.merging(value) { _, new in new } as CFDictionary, nil))
            defaults.set(account, forKey: accountPreference(id))
        } else if status == errSecItemNotFound {
            try check(SecItemAdd(lookup.merging(value) { _, new in new } as CFDictionary, nil))
        } else { try check(status) }
    }

    func delete(_ id: UUID) throws {
        try check(Self.interactionStatus)
        let status = SecItemDelete(query(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
        defaults.removeObject(forKey: accountPreference(id))
    }
}

final class ModelStore: ObservableObject {
    @Published private(set) var configs: [ModelConfig]
    private(set) var selected: ModelSelection?
    var selections: [ModelSelection] {
        configs.flatMap { config in config.models.map { ModelSelection(configID: config.id, model: $0) } }
    }
    var changed: (() -> Void)?
    private let defaults: UserDefaults
    let keys: ModelCredentials

    init(defaults: UserDefaults = .standard, keys: ModelCredentials = CredentialStore()) {
        self.defaults = defaults
        self.keys = keys
        configs = defaults.data(forKey: "models").flatMap { try? JSONDecoder().decode([ModelConfig].self, from: $0) } ?? []
        let saved = defaults.string(forKey: "selectedModel").flatMap(UUID.init(uuidString:))
        let savedName = defaults.string(forKey: "selectedModelName")
        selected = selections.first { $0.configID == saved && $0.model == savedName }
            ?? selections.first { $0.configID == saved } ?? selections.first
    }

    func select(_ selection: ModelSelection?) {
        selected = selection
        defaults.set(selection?.model, forKey: "selectedModelName")
        defaults.set(selection?.configID.uuidString, forKey: "selectedModel")
        changed?()
    }

    func save(_ config: ModelConfig, key: String) throws {
        try keys.save(key, for: config.id)
        if let index = configs.firstIndex(where: { $0.id == config.id }) { configs[index] = config }
        else { configs.append(config) }
        defaults.set(try JSONEncoder().encode(configs), forKey: "models")
        select(selected.flatMap { selections.contains($0) ? $0 : nil } ?? selections.first { $0.configID == config.id } ?? selections.first)
    }

    func delete(_ id: UUID) throws {
        guard let index = configs.firstIndex(where: { $0.id == id }) else { return }
        try keys.delete(id)
        configs.remove(at: index)
        defaults.set(try JSONEncoder().encode(configs), forKey: "models")
        select(selected?.configID == id ? selections.first : selected)
    }
}
