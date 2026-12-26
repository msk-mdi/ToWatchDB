import SwiftData
import SwiftUI
import ToWatchCore

@main
struct ToWatchDBApp: App {
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    #endif
    #if DEBUG && os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    @AppStorage(ThemeColor.appIconKey) private var appIcon: ThemeColor = .coral
    #if DEBUG
    // Sample-data and snapshot runs use a throwaway in-memory library.
    @State private var appState = AppState(inMemory: DebugTools.usesSampleData)
    #else
    @State private var appState = AppState()
    #endif
    /// What the App Shortcut parameters were last updated with (see `AppState.shortcutsContent`). Kept across
    /// launches: a launch where nothing changed skips the update, which asks for every show's progress.
    @AppStorage("shortcutsContent") private var shortcutsContent = 0

    init() {
        // Posters are requested constantly while scrolling; a larger shared cache keeps them local. Mostly on disk:
        // decoded images are kept by `ImageCache`, so their downloaded bytes in memory too were a second copy.
        URLCache.shared = URLCache(memoryCapacity: 8 << 20, diskCapacity: 512 << 20)
    }

    var body: some Scene {
        WindowGroup(id: AppCommands.mainWindowID) {
            RootView()
                .replacedOnceErased(appState)
                .environment(appState)
                .themed()
                .task {
                    #if DEBUG
                    #if os(macOS)
                    if DebugTools.opensSettings { openSettings() }
                    #endif
                    await DebugTools.runIfRequested(appState)
                    #endif
                    // Every show's progress, in the background, before the first list is opened or Siri asks.
                    appState.warmShowProgress()
                    await appState.refreshLibrary()
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    // Teach Siri the current show and movie names for phrases like "Mark Severance watched".
                    // On Mac the app becomes active every time it comes to the front, so only when what Siri is
                    // taught changed: updating walks every show's episodes, and most saves (a refresh, a sync)
                    // change neither the names nor the next episodes. After a moment, so the hash (worked out
                    // off the main thread, but reading the same store) doesn't compete with the first frame.
                    if phase == .active {
                        Task {
                            try? await Task.sleep(for: .seconds(1))
                            let content = await appState.shortcutsContent()
                            if shortcutsContent != content, appState.erasure == nil {
                                shortcutsContent = content
                                ToWatchShortcuts.updateAppShortcutParameters()
                            }
                        }
                    }
                    appState.syncWithDropbox(for: phase)
                    if phase == .active { Task { await appState.refreshLibraryIfDue() } }
                    #if os(iOS)
                    if phase == .background {
                        appState.scheduleBackgroundRefresh()
                        appState.eraseLeftovers()
                    }
                    #endif
                }
                .onChange(of: appIcon, initial: true) { _, icon in icon.applyAsAppIcon() }
        }
        .modelContainer(appState.container)
        .commands { AppCommands(appState: appState) }
        #if os(macOS)
        .defaultSize(width: 1200, height: 800)
        #else
        // Registers the handler and completes the task when it returns; iOS ending it early cancels it.
        .backgroundTask(.appRefresh(AppState.backgroundRefreshID)) { [appState] in
            await appState.refreshInBackground()
        }
        #endif

        // A single title in its own window ("Open in New Window" on iPad and Mac).
        WindowGroup("Title", for: TitleReference.self) { $reference in
            TitleWindow(reference: reference)
                .replacedOnceErased(appState)
                .environment(appState)
                .themed()
        }
        .modelContainer(appState.container)
        #if os(macOS)
        .defaultSize(width: 900, height: 900)
        #endif

        #if os(macOS)
        Settings {
            SettingsView()
                .replacedOnceErased(appState)
                .environment(appState)
                .themed()
                .modelContainer(appState.container)
        }
        .windowResizability(.contentMinSize)
        #endif
    }
}

/// The movie or show on screen in the focused window, for the Title menu.
enum FocusedTitle {
    case movie(Movie)
    case show(TVShow)
}

extension FocusedValues {
    @Entry var focusedTitle: FocusedTitle?
}

struct AppCommands: Commands {
    static let mainWindowID = "main"

    let appState: AppState
    @FocusedValue(\.focusedTitle) private var title
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        #if os(macOS)
        // Replaces File ▸ New Window, which also claimed ⌘N and so shadowed Search TMDB.
        // There's one main window; title windows open from a poster's context menu.
        CommandGroup(replacing: .newItem) { fileCommands }
        CommandGroup(before: .windowList) {
            Button("Library Window") { openWindow(id: Self.mainWindowID) }
                .keyboardShortcut("0")
                .disabled(appState.mainWindowCount > 0)
            Divider()
        }
        #else
        CommandGroup(after: .newItem) { fileCommands }
        #endif
        CommandGroup(after: .importExport) {
            Button("Import Backup…") { inMainWindow { appState.fileRequest = .importBackup } }
                .keyboardShortcut("i", modifiers: [.command, .shift])
            Button("Import List of Titles…") { inMainWindow { appState.fileRequest = .importList } }
            Button("Export Backup…") { inMainWindow { appState.fileRequest = .exportBackup } }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Button("Export as CSV…") { inMainWindow { appState.fileRequest = .exportCSV } }
        }
        CommandMenu("Library") {
            LibrarySyncCommands(appState: appState)
            Divider()
            Button("Next to Watch") { show(.nextToWatch) }
                .keyboardShortcut("1")
            Button("Upcoming") { show(.upcoming) }
                .keyboardShortcut("2")
            Button("Backlog") { show(.backlog) }
                .keyboardShortcut("3")
            Button("All Titles") { show(.all) }
                .keyboardShortcut("4")
            Button("Stats") { show(.stats) }
                .keyboardShortcut("5")
        }
        CommandMenu("Title") { titleCommands }
    }

    @ViewBuilder
    private var fileCommands: some View {
        Button("Search TMDB") { show(.search) }
            .keyboardShortcut("n")
        Divider()
        Button("New Space…") { inMainWindow { appState.collectionEditor = .newSpace() } }
        Button("New Smart List…") { inMainWindow { appState.collectionEditor = .newSmartList } }
        Button("New Tag…") { inMainWindow { appState.collectionEditor = .newTag() } }
    }

    private func show(_ tab: AppTab) {
        inMainWindow { appState.selectedTab = tab }
    }

    /// On macOS the app keeps running with its main window closed; reopen it so the command isn't lost.
    private func inMainWindow(_ action: () -> Void) {
        #if os(macOS)
        let isMainWindow = { (window: NSWindow) in window.identifier?.rawValue.hasPrefix("\(Self.mainWindowID)-") == true }
        if appState.mainWindowCount == 0 {
            openWindow(id: Self.mainWindowID)
        } else if NSApp.keyWindow.map(isMainWindow) != true, let window = NSApp.windows.first(where: isMainWindow) {
            // Requests wait for an active window that presents them, and the Settings window doesn't: from
            // there, a command did nothing until the main window was clicked.
            window.makeKeyAndOrderFront(nil)
        }
        #endif
        action()
    }

    @ViewBuilder
    private var titleCommands: some View {
        let library = appState.library
        switch title {
        // The focused title can be deleted (by a sync, say) before its window redraws; a deleted model can't be read.
        case let .movie(movie) where movie.isLive:
            Button(movie.isWatched ? "Mark as Not Watched" : "Mark as Watched") { library.setWatched(movie, !movie.isWatched) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!movie.isWatched && !movie.isReleased())
            Button(movie.isInBacklog ? "Remove from Backlog" : "Add to Backlog") { library.setBacklog(movie, !movie.isInBacklog) }
                .keyboardShortcut("b", modifiers: [.command, .shift])
            Button(movie.isFavorite ? "Remove from Favorites" : "Add to Favorites") { library.setFavorite(movie, !movie.isFavorite) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Divider()
            Button("Refresh Title") { Task { await appState.perform { try await $0.refresh(movie) } } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        case let .show(show) where show.isLive:
            let next = show.nextEpisodeToWatch()
            Button(next.map { "Mark \($0.code) as Watched" } ?? "Mark Next Episode as Watched") {
                if let next { library.setWatched(next, true) }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(next == nil)
            Button(show.isInBacklog ? "Remove from Backlog" : "Add to Backlog") { library.setBacklog(show, !show.isInBacklog) }
                .keyboardShortcut("b", modifiers: [.command, .shift])
            Button(show.isFavorite ? "Remove from Favorites" : "Add to Favorites") { library.setFavorite(show, !show.isFavorite) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Button(show.isAbandoned ? "Resume Watching" : "Abandon Show") { library.setAbandoned(show, !show.isAbandoned) }
            Divider()
            Button("Refresh Title") { Task { await appState.perform { try await $0.refresh(show) } } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        default:
            Text("Open a movie or show to use these commands")
        }
    }
}

#if os(macOS)
/// Syncs unsynced edits before quitting. A Mac app never goes to the background, so without this an edit made
/// just before quitting reached other devices only after the next launch.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static weak var appState: AppState?

    /// Switching apps leaves the scene phase alone on Mac (only hiding the app changes it).
    @MainActor
    func applicationDidBecomeActive(_ notification: Notification) {
        guard let appState = Self.appState else { return }
        Task { await appState.refreshLibraryIfDue() }
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState = Self.appState, appState.needsSyncBeforeQuit else { return .terminateNow }
        Task {
            await appState.syncBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
#endif

/// Refresh and Sync, in their own view: reading the refresh and sync state in the commands' body redrew every
/// menu (and worked out the focused show's next episode) each time a sync or refresh started or stopped.
private struct LibrarySyncCommands: View {
    let appState: AppState

    var body: some View {
        Button("Refresh Library") { Task { await appState.refreshLibrary(force: true) } }
            .keyboardShortcut("r")
            .disabled(appState.isRefreshing)
        Button("Sync with Dropbox") { appState.syncWithDropbox() }
            .disabled(!appState.dropbox.isConnected || appState.dropbox.isSyncing)
    }
}
