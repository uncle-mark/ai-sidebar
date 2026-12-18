import AppKit
import Carbon

private final class SidebarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var dismiss: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command,
              let editor = firstResponder as? NSTextView else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": editor.copy(nil)
        case "v" where editor.isEditable: editor.paste(nil)
        case "x" where editor.isEditable: editor.cut(nil)
        case "a": editor.selectAll(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) { dismiss?() }
}

private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let panel = SidebarPanel(contentRect: .zero, styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: true)
    private let models = ModelStore()
    private lazy var conversation = Conversation(store: models)
    private lazy var settings = SettingsWindow(store: models)
    private var status: NSStatusItem!
    private let toggleItem = NSMenuItem()
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var showing = false
    private var animation: Timer?
    private var resizedSize: NSSize?
    private var verticalCenter: CGFloat = 0.5
    private var area = NSRect.zero

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mainMenu = NSMenu()
        let editItem = mainMenu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", #selector(NSText.cut(_:)), "x"),
                                     ("复制", #selector(NSText.copy(_:)), "c"),
                                     ("粘贴", #selector(NSText.paste(_:)), "v"),
                                     ("全选", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        editItem.submenu = edit
        NSApp.mainMenu = mainMenu
        panel.delegate = self
        panel.minSize = NSSize(width: 300, height: 320)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = conversation
        panel.initialFirstResponder = conversation.input
        conversation.dismiss = { [weak self] in self?.setVisible(false) }
        panel.dismiss = conversation.dismiss
        conversation.openSettings = { [weak self] in self?.settings.show() }

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            .flatMap { NSImage(contentsOf: $0) }
        icon?.size = NSSize(width: 22, height: 22)
        icon?.accessibilityDescription = "AI-Sidebar"
        status.button?.image = icon ?? NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "AI-Sidebar")
        status.button?.toolTip = "AI-Sidebar"
        let menu = NSMenu()
        toggleItem.title = "显示侧边栏"
        toggleItem.target = self
        toggleItem.action = #selector(toggle)
        menu.addItem(toggleItem)
        if !registerShortcut() {
            let warning = menu.addItem(withTitle: "⌘P 注册失败，请使用菜单打开", action: nil, keyEquivalent: "")
            warning.isEnabled = false
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        status.menu = menu
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.dismissOnOutsideClick(event)
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.dismissOnOutsideClick(event)
        }
        setVisible(true)
    }

    private func dismissOnOutsideClick(_ event: NSEvent) {
        guard showing, event.window !== panel else { return }
        let location = event.locationInWindow
        let screenLocation = event.window?.convertPoint(toScreen: location) ?? location
        if !panel.frame.contains(screenLocation) {
            setVisible(false)
        }
    }

    private func registerShortcut() -> Bool {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let result = InstallEventHandler(target, { _, _, data in
            guard let data else { return OSStatus(eventNotHandledErr) }
            Unmanaged<AppDelegate>.fromOpaque(data).takeUnretainedValue().toggle()
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { return false }
        let id = EventHotKeyID(signature: 0x53444252, id: 1)
        return RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey), id, target, 0, &hotKey) == noErr
    }

    @objc private func toggle() { setVisible(!showing) }

    @objc private func screensChanged() {
        guard panel.isVisible else { return }
        animation?.invalidate()
        animation = nil
        if showing {
            let screen = panel.screen ?? pointerScreen
            if let screen {
                area = screen.visibleFrame
                panel.setFrame(frame(visible: true), display: true)
            }
        } else {
            panel.orderOut(nil)
        }
    }

    private var pointerScreen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        resizedSize = panel.frame.size
        guard let screen = panel.screen else { return }
        area = screen.visibleFrame
        verticalCenter = (panel.frame.midY - area.minY) / area.height
        panel.setFrame(frame(visible: showing), display: true)
    }

    private func frame(visible: Bool) -> NSRect {
        let width = min(resizedSize?.width ?? 380, area.width)
        let height = min(resizedSize?.height ?? (area.height * 0.8).rounded(), area.height)
        let y = min(max(area.minY, area.minY + area.height * verticalCenter - height / 2), area.maxY - height)
        return NSRect(x: visible ? area.maxX - width : area.maxX,
                      y: y, width: width, height: height)
    }

    private func setVisible(_ visible: Bool) {
        guard showing != visible else { return }
        animation?.invalidate()
        animation = nil
        if visible {
            guard let screen = pointerScreen else { return }
            if !panel.isVisible || area != screen.visibleFrame {
                area = screen.visibleFrame
                panel.setFrame(frame(visible: false), display: false)
            }
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(conversation.input)
        }
        showing = visible
        toggleItem.title = visible ? "收起侧边栏" : "显示侧边栏"
        let end = frame(visible: visible)
        let start = panel.frame.minX
        let distance = end.minX - start
        let duration = 0.16 * min(1, abs(distance) / end.width)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || duration < 0.001 {
            panel.setFrame(end, display: true)
            if !visible { panel.orderOut(nil) }
            return
        }
        let began = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let t = min(1, (ProcessInfo.processInfo.systemUptime - began) / duration)
            let x = end.minX - distance * pow(1 - t, 3)
            self.panel.setFrameOrigin(NSPoint(x: x, y: end.minY))
            if t >= 1 {
                timer.invalidate()
                self.animation = nil
                if !visible { self.panel.orderOut(nil) }
            }
        }
        animation = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        animation?.invalidate()
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}

let app = NSApplication.shared
private let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
