import Foundation

private final class TestKeys: ModelCredentials {
    var values: [UUID: String] = [:]
    func read(_ id: UUID) throws -> String {
        guard let key = values[id] else { throw SidebarError("Missing test credential") }
        return key
    }
    func save(_ key: String, for id: UUID) throws { values[id] = key }
    func delete(_ id: UUID) throws { values[id] = nil }
}

private final class ControlledAPI: URLProtocol {
    static var timeoutNext = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        precondition(url.host == "controlled.invalid")
        let path = url.path
        let native = path.hasPrefix("/native/")
        let token = request.value(forHTTPHeaderField: native ? "x-api-key" : "Authorization")
        precondition(request.value(forHTTPHeaderField: native ? "Authorization" : "x-api-key") == nil)
        precondition(request.value(forHTTPHeaderField: "anthropic-version") == (native ? "2023-06-01" : nil))
        var status = 200
        let json: String
        if token != (native ? "test-key" : "Bearer test-key") {
            status = 401
            json = #"{"error":{"message":"invalid key"}}"#
        } else if path.hasSuffix("/models") {
            precondition(path == (native ? "/native/models" : "/override/models"))
            precondition(request.httpMethod == "GET")
            if native && !(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).contains(URLQueryItem(name: "after_id", value: "listed")) {
                json = #"{"data":[{"id":"listed"}],"has_more":true,"last_id":"listed"}"#
            } else {
                json = native ? #"{"data":[{"id":"second"}],"has_more":false}"# : #"{"data":[{"id":"listed"}]}"#
            }
        } else {
            precondition(path == (native ? "/native/messages" : "/override/chat/completions"))
            precondition(request.httpMethod == "POST")
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition((body["max_tokens"] as? Int != nil) == native)
            precondition(body["stream"] as? Bool == true)
            let model = body["model"] as! String
            precondition(["listed", "legacy", "second"].contains(model))
            let messages = body["messages"] as! [[String: String]]
            if messages.last?["content"] == "follow up" {
                precondition(messages.map { $0["role"]! } == ["user", "assistant", "user"])
                precondition(messages[1]["content"] == "OK")
            }
            if ControlledAPI.timeoutNext {
                ControlledAPI.timeoutNext = false
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            if messages.last?["content"] == "hello" {
                let events = native ? [
                    #"{"delta":{"type":"text_delta","text":"O"}}"#,
                    #"{"delta":{"type":"text_delta","text":"K"}}"#,
                    #"{"type":"message_stop"}"#
                ] : [
                    #"{"choices":[{"delta":{"content":"O"}}]}"#,
                    #"{"choices":[{"delta":{"content":"K"}}]}"#,
                    "[DONE]"
                ]
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "text/event-stream"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                for event in events {
                    client?.urlProtocol(self, didLoad: Data("data: \(event)\n\n".utf8))
                }
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            json = native ? #"{"content":[{"type":"text","text":"O"},{"type":"thinking"},{"type":"text","text":"K"}]}"#
                : #"{"choices":[{"message":{"content":"OK"}}]}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
struct ProviderChecks {
    @MainActor static func main() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = TestKeys()
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [ControlledAPI.self]
        let session = URLSession(configuration: settings)
        let root = "https://controlled.invalid"
        let legacyID = UUID()
        let legacyURL = root + "/override/chat/completions"
        defaults.set(try JSONSerialization.data(withJSONObject: [
            ["id": legacyID.uuidString, "model": "legacy", "url": legacyURL]
        ]), forKey: "models")
        defaults.set(legacyID.uuidString, forKey: "selectedModel")
        try keys.save("test-key", for: legacyID)
        let store = ModelStore(defaults: defaults, keys: keys)
        precondition(ModelProvider.allCases.map { ModelDraft(store: store, provider: $0).address } == [
            "https://api.deepseek.com/v1", "https://dashscope.aliyuncs.com/compatible-mode/v1",
            "https://ark.cn-beijing.volces.com/api/v3", "https://api.moonshot.cn/v1",
            "https://api.openai.com/v1", "https://api.anthropic.com/v1", "https://api.x.ai/v1", ""
        ])
        for (provider, suffix) in [(ModelProvider.anthropic, "/native"), (.anthropic, "/native/messages"),
                                    (.anthropic, "/override/chat/completions"), (.doubao, "/override"),
                                    (.doubao, "/override/chat/completions")] {
            let draft = ModelDraft(store: store, provider: provider)
            draft.address = root + suffix
            draft.key = "test-key"
            let expected = suffix.hasPrefix("/native") ? ["listed", "second"] : ["listed"]
            await draft.verify(session: session)
            precondition(draft.verified)
            let saved = store.configs.last!
            precondition(saved.id == draft.id && saved.models == expected && saved.url.absoluteString == draft.address)
            let originalCount = store.configs.count
            draft.address += "?revision=2"
            precondition(!draft.verified)
            await draft.verify(session: session)
            let edited = store.configs.last!
            precondition(store.configs.count == originalCount && edited.id == saved.id && edited.url.absoluteString == draft.address)
            draft.key = "wrong"
            let changedAddress = draft.address.replacingOccurrences(of: "/native", with: "/native/changed").replacingOccurrences(of: "/override", with: "/override/changed")
            draft.address = changedAddress
            await draft.verify(session: session)
            precondition(draft.status.contains("401") && draft.key == "wrong" && draft.address == changedAddress)
            precondition(store.configs.last == edited && keys.values[saved.id] == "test-key")
        }
        precondition(store.selected == ModelSelection(configID: legacyID, model: "legacy"))
        let second = store.selections.first { $0.model == "second" }!
        store.select(second)
        let restored = ModelStore(defaults: defaults, keys: keys)
        precondition(restored.configs == store.configs && restored.selected == second)
        precondition(restored.configs.first?.provider == .custom && restored.configs.first?.url.absoluteString == legacyURL)
        for selection in restored.selections {
            let config = restored.configs.first { $0.id == selection.configID }!
            let chat = ChatSession()
            let api = {
                var client = try ChatAPI(config.url.absoluteString, key: keys.read(config.id), provider: config.provider)
                client.session = session
                return client
            }
            ControlledAPI.timeoutNext = true
            chat.send("hello", model: selection.model, api: api)
            while chat.pending { await Task.yield() }
            precondition(chat.error != nil)
            var updates: [String] = []
            chat.streamed = { [weak chat] in updates.append(chat?.partial ?? "") }
            chat.retry(model: selection.model, api: api)
            while chat.pending { await Task.yield() }
            precondition(updates == ["O", "OK"])
            chat.send("follow up", model: selection.model, api: api)
            while chat.pending { await Task.yield() }
            precondition(chat.messages.count == 4 && chat.messages.last?.content == "OK")
        }
        print("Provider checks passed")
    }
}
