import AppKit

private func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
    NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
}

private extension NSView {
    func fill(_ background: NSColor, radius: CGFloat = 0) {
        wantsLayer = true
        layer?.backgroundColor = background.cgColor
        layer?.cornerRadius = radius
    }
}

final class Composer: NSTextView {
    var send: (() -> Void)?
    var dismiss: (() -> Void)?
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { focusChanged?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { focusChanged?(false) }
        return accepted
    }

    private var confirmingCandidate = false

    override func keyDown(with event: NSEvent) {
        confirmingCandidate = hasMarkedText()
        defer { confirmingCandidate = false }
        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(insertNewline(_:)) || selector == #selector(insertLineBreak(_:)) {
            guard !confirmingCandidate && !hasMarkedText() else { return }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                insertText("\n", replacementRange: selectedRange())
            } else {
                send?()
            }
        } else if selector == #selector(cancelOperation(_:)), !confirmingCandidate && !hasMarkedText() {
            dismiss?()
        } else {
            super.doCommand(by: selector)
        }
    }
}

private final class History: NSView {
    override var isFlipped: Bool { true }
}

private final class ModelButton: NSButton {
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }
}

private final class MessageActionButton: NSButton {
    weak var messageLabel: MessageLabel?
    private var hoverArea: NSTrackingArea?
    private var hovered = false
    private var flashUntil = Date.distantPast

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
        hovered = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        flashUntil = Date().addingTimeInterval(0.35)
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in self?.needsDisplay = true }
        return super.sendAction(action, to: target)
    }

    override func draw(_ dirtyRect: NSRect) {
        let pressed = isHighlighted || Date() < flashUntil
        if hovered || pressed {
            NSColor.white.withAlphaComponent(pressed ? 0.36 : 0.18).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }

    init(symbol: String, title: String, label: MessageLabel, target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        messageLabel = label
        self.target = target
        self.action = action
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        if image == nil && symbol == "quote.opening" {
            self.title = "“"
            font = .systemFont(ofSize: 20, weight: .semibold)
            imagePosition = .noImage
        } else {
            imagePosition = .imageOnly
        }
        isBordered = false
        contentTintColor = .white
        toolTip = title
        setAccessibilityLabel(title)
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class Conversation: NSView {
    let input = Composer()
    var dismiss: (() -> Void)?
    private let backdrop = NSVisualEffectView()
    private let shade = NSView()
    private let history = History()
    private let scroll = NSScrollView()
    private let rows = NSStackView()

    var openSettings: (() -> Void)?
    private let store: ModelStore
    private let picker = ModelButton()
    private let modelName = NSTextField(wrappingLabelWithString: "")
    private let modelMenu = NSMenu()
    private weak var streamingLabel: MessageLabel?
    private lazy var pickerWidth = picker.widthAnchor.constraint(equalToConstant: 0)
    private let configure = NSButton(title: "配置模型", target: nil, action: nil)
    private var sessions: [ModelSelection: ChatSession] = [:]

    init(store: ModelStore) {
        self.store = store
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        backdrop.material = .sidebar
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        for view in [backdrop, shade] {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        UserDefaults.standard.register(defaults: [SidebarAppearance.transparencyKey: SidebarAppearance.defaultTransparency])
        NotificationCenter.default.addObserver(self, selector: #selector(updateTransparency),
            name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
        updateTransparency()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateTransparency),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        let title = NSTextField(labelWithString: "对话")
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        let close = NSButton(image: NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "收起侧边栏")!, target: self, action: #selector(hidePanel))
        close.isBordered = false
        close.toolTip = "收起侧边栏 (Esc)"
        let gear = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")!,
                            target: self, action: #selector(settings))
        gear.isBordered = false
        gear.toolTip = "设置"
        let newChat = NSButton(image: NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "开启新对话")!,
                               target: self, action: #selector(startNewChat))
        newChat.isBordered = false
        newChat.toolTip = "开启新对话"
        newChat.setAccessibilityLabel("开启新对话")
        picker.target = self
        picker.action = #selector(showModels)
        picker.setAccessibilityLabel("模型")
        picker.title = ""
        picker.bezelStyle = .regularSquare
        modelName.font = .systemFont(ofSize: 13)
        modelName.lineBreakMode = .byCharWrapping
        modelName.setContentCompressionResistancePriority(.required, for: .vertical)
        let arrow = NSImageView(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)!)
        for view in [modelName, arrow] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            picker.addSubview(view)
        }
        configure.target = self
        configure.action = #selector(settings)
        let box = NSView()
        box.fill(color(0.10, 0.10, 0.11), radius: 12)
        box.layer?.borderWidth = 1
        let idleBorder = color(0.35, 0.35, 0.37).cgColor
        let focusBorder = color(0.78, 0.69, 1).cgColor
        box.layer?.borderColor = idleBorder
        input.focusChanged = { [weak box] focused in
            box?.layer?.borderColor = focused ? focusBorder : idleBorder
        }
        for view in [title, close, gear, newChat, scroll, box] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for control in [picker, configure] {
            control.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(control)
        }
        pickerWidth.priority = .defaultHigh
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = history
        history.translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 10
        rows.translatesAutoresizingMaskIntoConstraints = false
        history.addSubview(rows)

        let editor = NSScrollView()
        editor.translatesAutoresizingMaskIntoConstraints = false
        editor.drawsBackground = false
        editor.hasVerticalScroller = true
        editor.autohidesScrollers = true
        box.addSubview(editor)
        input.isRichText = false
        input.allowsUndo = true
        input.drawsBackground = false
        input.font = .systemFont(ofSize: 15)
        input.textColor = .white
        input.insertionPointColor = .white
        input.autoresizingMask = [.width]
        input.isVerticallyResizable = true
        input.isHorizontallyResizable = false
        input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        input.textContainer?.widthTracksTextView = true
        input.setAccessibilityLabel("消息")
        editor.documentView = input
        input.send = { [weak self] in self?.send() }
        input.dismiss = { [weak self] in self?.dismiss?() }

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            close.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            gear.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -12),
            gear.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            newChat.trailingAnchor.constraint(equalTo: gear.leadingAnchor, constant: -12),
            newChat.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            picker.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            picker.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            picker.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -8),
            pickerWidth,
            modelName.leadingAnchor.constraint(equalTo: picker.leadingAnchor, constant: 12),
            modelName.topAnchor.constraint(equalTo: picker.topAnchor, constant: 5),
            modelName.bottomAnchor.constraint(equalTo: picker.bottomAnchor, constant: -5),
            arrow.leadingAnchor.constraint(equalTo: modelName.trailingAnchor, constant: 8),
            arrow.trailingAnchor.constraint(equalTo: picker.trailingAnchor, constant: -10),
            arrow.centerYAnchor.constraint(equalTo: picker.centerYAnchor),
            arrow.widthAnchor.constraint(equalToConstant: 12),
            configure.leadingAnchor.constraint(equalTo: picker.leadingAnchor),
            configure.centerYAnchor.constraint(equalTo: picker.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: box.topAnchor, constant: -12),
            history.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            history.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            history.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.leadingAnchor.constraint(equalTo: history.leadingAnchor, constant: 16),
            rows.trailingAnchor.constraint(equalTo: history.trailingAnchor, constant: -16),
            rows.topAnchor.constraint(equalTo: history.topAnchor, constant: 8),
            rows.bottomAnchor.constraint(equalTo: history.bottomAnchor, constant: -8),
            box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            box.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            editor.heightAnchor.constraint(equalToConstant: 82),
            editor.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            editor.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            editor.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 6),
            editor.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10)
        ])
        store.changed = { [weak self] in self?.reloadModels() }
        reloadModels()
    }

    required init?(coder: NSCoder) { fatalError() }
    @objc private func updateTransparency() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        backdrop.isHidden = reduce
        let transparency = min(1, max(0, UserDefaults.standard.double(forKey: SidebarAppearance.transparencyKey)))
        let opacity = CGFloat(1 - transparency)
        backdrop.alphaValue = opacity
        shade.fill(.black.withAlphaComponent(reduce ? 1 : opacity))
    }

    @objc private func hidePanel() { dismiss?() }
    @objc private func settings() { openSettings?() }

    @objc private func startNewChat() {
        if let selection = store.selected {
            sessions.removeValue(forKey: selection)
        }
        render()
        window?.makeFirstResponder(input)
    }

    @objc private func showModels() {
        modelMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: picker.bounds.minY), in: picker)
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? ModelSelection else { return }
        store.select(id)
        window?.makeFirstResponder(input)
    }

    private func reloadModels() {
        let choices = store.selections
        let groups = Dictionary(grouping: choices, by: \.model)
        modelMenu.removeAllItems()
        for config in store.configs {
            for model in config.models {
                let selection = ModelSelection(configID: config.id, model: model)
                let item = NSMenuItem()
                item.title = groups[model]?.count == 1 ? model : "\(model) · \(config.url.absoluteString)"
                item.representedObject = selection
                item.target = self
                item.action = #selector(selectModel(_:))
                item.state = selection == store.selected ? .on : .off
                modelMenu.addItem(item)
            }
        }
        let title = store.selected?.model ?? ""
        modelName.stringValue = title
        picker.setAccessibilityValue(title)
        let font = modelName.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        pickerWidth.constant = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 50
        picker.isHidden = choices.isEmpty
        configure.isHidden = !picker.isHidden
        let available = Set(choices)
        sessions = sessions.filter { available.contains($0.key) }
        render()
    }

    private func render() {
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let session = store.selected.flatMap { sessions[$0] }
        if session?.messages.isEmpty != false {
            appendStatus("回车发送，Shift + 回车换行")
        }
        for message in session?.messages ?? [] { append(message.content, outgoing: message.role == "user") }
        streamingLabel = nil
        if let session, !session.partial.isEmpty {
            streamingLabel = append(session.partial, outgoing: false)
        } else if session?.pending == true {
            appendStatus("正在等待回复…")
        }
        if let error = session?.error {
            appendStatus(error, textColor: .labelColor)
            rows.addArrangedSubview(NSButton(title: "重试", target: self, action: #selector(retry)))
        }
        scrollToLatest()
    }

    private func scrollToLatest() {
        layoutSubtreeIfNeeded()
        if let latest = rows.arrangedSubviews.last { latest.scrollToVisible(NSRect(x: 0, y: latest.isFlipped ? latest.bounds.maxY - 1 : 0, width: 1, height: 1)) }
    }

    @objc private func retry() { submit(retry: true) }
    private func send() { submit(retry: false) }

    private func submit(retry: Bool) {
        guard let selection = store.selected, let config = store.configs.first(where: { $0.id == selection.configID }) else { settings(); return }
        let session = sessions[selection] ?? ChatSession()
        guard !session.pending else { return }
        sessions[selection] = session
        session.changed = { [weak self] in
            if self?.store.selected == selection { self?.render() }
        }
        session.streamed = { [weak self, weak session] in
            guard let self, let session, self.store.selected == selection else { return }
            if let label = self.streamingLabel {
                label.markdown = session.partial
                self.scrollToLatest()
            } else {
                self.render()
            }
        }
        let api = { [store] in try ChatAPI(config.url.absoluteString, key: store.keys.read(config.id), provider: config.provider) }
        if retry { session.retry(model: selection.model, api: api) }
        else {
            let text = input.string
            guard session.error == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            input.string = ""
            input.undoManager?.removeAllActions()
            session.send(text, model: selection.model, api: api)
        }
        window?.makeFirstResponder(input)
    }

    private func appendStatus(_ text: String, textColor: NSColor = .secondaryLabelColor) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = textColor
        label.isSelectable = true
        rows.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
    }

    @objc private func copyMessage(_ sender: MessageActionButton) {
        guard let text = sender.messageLabel?.markdown else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func quoteMessage(_ sender: MessageActionButton) {
        guard let text = sender.messageLabel?.markdown else { return }
        window?.makeFirstResponder(input)
        if input.hasMarkedText() { input.unmarkText() }
        let draft = input.string
        let separator = draft.isEmpty || draft.hasSuffix("\n") ? "" : "\n"
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        let quote = lines.map { "> " + $0 }.joined(separator: "\n")
        input.insertText(separator + quote + "\n\n", replacementRange: NSRange(location: draft.utf16.count, length: 0))
        input.scrollRangeToVisible(input.selectedRange())
    }

    @discardableResult private func append(_ message: String, outgoing: Bool) -> MessageLabel {
        let row = NSView()
        let bubble = NSView()
        bubble.fill(outgoing ? color(15/255, 44/255, 85/255) : color(80/255, 50/255, 138/255), radius: 12)
        let label = MessageLabel(wrappingLabelWithString: "")
        label.isSelectable = true
        label.allowsEditingTextAttributes = true
        label.markdown = message
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        let copy = MessageActionButton(symbol: "doc.on.doc", title: "复制消息", label: label, target: self, action: #selector(copyMessage(_:)))
        let quote = MessageActionButton(symbol: "quote.opening", title: "引用消息", label: label, target: self, action: #selector(quoteMessage(_:)))
        let actions = NSStackView(views: [copy, quote])
        actions.orientation = .horizontal
        actions.spacing = 2
        for view in [row, bubble, label, actions] { view.translatesAutoresizingMaskIntoConstraints = false }
        rows.addArrangedSubview(row)
        row.addSubview(bubble)
        bubble.addSubview(label)
        row.addSubview(actions)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: rows.widthAnchor),
            bubble.topAnchor.constraint(equalTo: row.topAnchor),
            label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -8),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: 0.88),
            outgoing ? bubble.trailingAnchor.constraint(equalTo: row.trailingAnchor) : bubble.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 11),
            label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -11),
            label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 8),
            actions.topAnchor.constraint(equalTo: bubble.bottomAnchor, constant: 2),
            actions.leadingAnchor.constraint(greaterThanOrEqualTo: row.leadingAnchor),
            actions.trailingAnchor.constraint(equalTo: bubble.trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])
        return label
    }
}
