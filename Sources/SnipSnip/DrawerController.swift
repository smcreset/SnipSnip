import AppKit
import SwiftUI

/// The menu bar icon and the drawer under it. The drawer is built once, at launch, so that
/// a click only has to show it.
final class DrawerController: NSObject, NSWindowDelegate {
    private static let size = NSSize(width: 456, height: 690)

    private let library: Library
    private weak var app: AppDelegate?
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let panel = DrawerPanel(
        contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
    private var closedAt = Date.distantPast
    private var closeAfterCopy: Task<Void, Never>?

    init(library: Library, app: AppDelegate) {
        self.library = library
        self.app = app
        super.init()
        setUpStatusItem()
        setUpPanel()
        #if DEBUG
        // Shows the drawer without taking the keyboard, for checking how it looks.
        if UserDefaults.standard.bool(forKey: "ShowDrawer") {
            Task {
                try? await Task.sleep(for: .seconds(1))
                let time = ContinuousClock().measure {
                    open(takingKeyboard: false)
                    panel.displayIfNeeded()
                }
                print("Drawer opened in \(time)")
                fflush(stdout)
            }
        }
        #endif
    }

    private func setUpStatusItem() {
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: "SnipSnip")
        button.target = self
        button.action = #selector(statusItemClicked)
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
    }

    private func setUpPanel() {
        panel.delegate = self
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .utilityWindow
        panel.isReleasedWhenClosed = false
        panel.title = "SnipSnip drawer"

        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 22
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true
        let content = NSHostingView(rootView: DrawerView(
            library: library,
            openLibrary: { [weak self] in self?.app?.showLibrary() },
            addSnippet: { [weak self] in self?.app?.addSnippet() },
            copied: { [weak self] in self?.closeSoon() },
            close: { [weak self] in self?.close() }))
        content.sizingOptions = []
        content.autoresizingMask = [.width, .height]
        background.addSubview(content)
        panel.contentView = background
        content.frame = background.bounds
        content.layoutSubtreeIfNeeded()
    }

    // MARK: Opening and closing

    var isVisible: Bool { panel.isVisible }

    func focusSearch() { library.searchRequests += 1 }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else if panel.isVisible {
            close()
        } else if closedAt.timeIntervalSinceNow < -0.2 {
            // Clicking the icon also takes the keyboard from an open drawer, which closes it
            // just before this runs. That click meant close, not open again.
            open()
        }
    }

    private func open(takingKeyboard: Bool = true) {
        closeAfterCopy?.cancel()
        library.isActive = true
        library.refresh()
        panel.setFrame(frame(), display: false)
        if takingKeyboard {
            panel.makeKeyAndOrderFront(nil)
            library.searchRequests += 1
        } else {
            panel.orderFrontRegardless()
        }
        statusItem.button?.highlight(true)
    }

    func close() {
        guard panel.isVisible else { return }
        closeAfterCopy?.cancel()
        closedAt = .now
        panel.orderOut(nil)
        statusItem.button?.highlight(false)
        // Start fresh next time, on the snippets saved last, and pause background observers.
        library.startOver(in: .recents)
        library.isActive = false
    }

    /// Leaves time to see that it worked, then returns the keyboard to the app being pasted into.
    private func closeSoon() {
        closeAfterCopy?.cancel()
        closeAfterCopy = Task {
            try? await Task.sleep(for: .seconds(0.5))
            if !Task.isCancelled { close() }
        }
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    /// Under the icon, and always fully on the screen.
    private func frame() -> NSRect {
        let icon = statusItem.button?.window?.frame ?? .zero
        let screen = (statusItem.button?.window?.screen ?? .main)?.visibleFrame ?? .zero
        // The menu bar can hide itself, and then the visible area includes the space it uses.
        let top = icon.isEmpty ? screen.maxY : min(screen.maxY, icon.minY)
        let height = min(Self.size.height, top - screen.minY - 16)
        let x = min(max(icon.midX - Self.size.width / 2, screen.minX + 8), screen.maxX - Self.size.width - 8)
        return NSRect(x: x, y: top - height - 6, width: Self.size.width, height: height)
    }

    private func showMenu() {
        close()
        let menu = NSMenu()
        for (title, action) in [("Open SnipSnip", #selector(openLibrary)), ("Add Snippet…", #selector(addSnippet))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit SnipSnip", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        guard let button = statusItem.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 6), in: button)
    }

    @objc private func openLibrary() { app?.showLibrary() }
    @objc fileprivate func addSnippet() { app?.addSnippet() }
}

/// Takes the keyboard for searching without making SnipSnip the active app.
private final class DrawerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { (delegate as? DrawerController)?.close() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "f":
                (delegate as? DrawerController)?.focusSearch()
                return true
            case "n":
                (delegate as? DrawerController)?.addSnippet()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
