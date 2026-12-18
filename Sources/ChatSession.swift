import Foundation

@MainActor
final class ChatSession {
    private(set) var messages: [Message] = []
    private(set) var error: String?
    private(set) var pending = false
    private(set) var partial = ""
    var streamed: (() -> Void)?
    private var task: Task<Void, Never>?
    var changed: (() -> Void)?

    func send(_ text: String, model: String, api: @escaping () throws -> ChatAPI) {
        guard !pending, error == nil else { return }
        messages.append(Message(role: "user", content: text))
        request(model: model, api: api)
    }

    func retry(model: String, api: @escaping () throws -> ChatAPI) {
        guard error != nil, !pending else { return }
        request(model: model, api: api)
    }

    private func request(model: String, api: @escaping () throws -> ChatAPI) {
        partial = ""
        pending = true
        error = nil
        changed?()
        let context = messages
        task = Task { [weak self] in
            do {
                let answer = try await api().reply(model: model, messages: context) { [weak self] text in
                    self?.partial += text
                    self?.streamed?()
                }
                self?.partial = ""
                self?.messages.append(Message(role: "assistant", content: answer))
            } catch { self?.error = error.localizedDescription }
            self?.pending = false
            self?.changed?()
        }
    }

    deinit { task?.cancel() }
}
