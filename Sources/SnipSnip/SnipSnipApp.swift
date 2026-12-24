import SnipSnipCore
import SwiftUI

@main
struct SnipSnipApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("SnipSnip", id: "library") {
            Group {
                switch delegate.library {
                case .success(let library):
                    LibraryView(library: library)
                case .failure(let error):
                    ContentUnavailableView("SnipSnip can't open its library", systemImage: "exclamationmark.triangle",
                                           description: Text(error.localizedDescription))
                }
            }
            .onAppear { delegate.libraryDidOpen { openWindow(id: "library") } }
            .onDisappear { delegate.libraryDidClose() }
        }
        .defaultSize(width: 1180, height: 760)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Snippet…") { delegate.addSnippet() }
                    .keyboardShortcut("n")
                Button("New Folder…") {
                    delegate.showLibrary()
                    try? delegate.library.get().folderEdit = .init()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandGroup(after: .textEditing) {
                Button("Find") { try? delegate.library.get().searchRequests += 1 }
                    .keyboardShortcut("f")
            }
        }
    }
}

/// Keeps SnipSnip in the menu bar whether or not the library window is open.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let library = Result { try Library(store: SnippetStore(folder: Surroundings.folder)) }
    private var drawer: DrawerController?
    private var openLibraryWindow: () -> Void = {}

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let store = try? library.get().store else { return }
        drawer = DrawerController(library: Library(store: store, section: .recents), app: self)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening SnipSnip again while it's running, from Finder for example.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showLibrary()
        return false
    }

    func showLibrary() {
        drawer?.close()
        NSApp.setActivationPolicy(.regular)
        openLibraryWindow()
        NSApp.activate()
    }

    func addSnippet() {
        showLibrary()
        try? library.get().isAdding = true
    }

    /// Only SwiftUI can reopen its window, so it hands over the way to do that.
    func libraryDidOpen(open: @escaping () -> Void) {
        openLibraryWindow = open
        NSApp.setActivationPolicy(.regular)
    }

    /// With no window open there's nothing for a Dock icon to show.
    func libraryDidClose() { NSApp.setActivationPolicy(.accessory) }
}
