#if os(iOS)
import BackgroundTasks
#endif
import Foundation
import SwiftUI
import ToWatchCore

/// Erase All Data: how far it got, and what it couldn't do.
struct Erasure {
    /// Something that's still on the device.
    enum Leftover {
        /// Keychain items on iOS, which deleting the app leaves behind.
        case secrets
        case settings
        case files
    }

    var isRunning = true
    var leftovers: [Leftover] = []
    /// Whether Dropbox and Seerr confirmed ending the sign-ins (or there were none). They're gone from the device
    /// either way.
    var endedDropboxSignIn = true
    var endedSeerrSession = true
}

extension AppState {
    /// Erases everything the app stored on this device. The library file in Dropbox and the Seerr server's data stay.
    ///
    /// The app isn't reset in place: it holds the library in open windows, caches, and running tasks, and any of them
    /// could write it back. Every window shows `ErasedView` instead, and nothing works again until the app restarts,
    /// which is then a first launch.
    ///
    /// The library's files are deleted, never its titles, so there's no deletion a sync could take to Dropbox. And
    /// Dropbox is disconnected before anything else, which stops a running sync at its next step.
    func eraseEverything() async {
        // A sample-data run must not touch the real library.
        guard !SharedLibrary.isInMemory, erasure == nil else { return }
        #if os(iOS)
        let background = UIApplication.shared.beginBackgroundTask(withName: "Erase All Data")
        defer { UIApplication.shared.endBackgroundTask(background) }
        #endif
        erasure = Erasure()

        let seerr = seerr
        let dropboxEnd = dropbox.disconnect()
        let seerrEnd = Task {
            do { try await seerr?.signOut() } catch { return false }
            return true
        }
        setSeerr(nil)
        setTokenOverride(nil)
        setOMDbKey(nil)
        // Before anything that waits: if the app is stopped now, the next launch can't sign in and sync again.
        _ = SecretStore.eraseAll()
        // The next screen says what's left.
        errorMessage = nil

        let refresh = stopLibraryWork()
        SharedLibrary.close()
        adoptSharedLibrary()
        #if os(iOS)
        BGTaskScheduler.shared.cancelAllTaskRequests()
        #endif
        // The library is empty now, which takes its titles out of Siri's phrases.
        ToWatchShortcuts.updateAppShortcutParameters()

        // What was running ends before its files go. A server that doesn't answer (a home server, away from home)
        // holds this up for 10 seconds at most.
        let syncEnd = Task { await dropbox.waitForSync() }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(10))
            dropboxEnd.cancel()
            seerrEnd.cancel()
            syncEnd.cancel()
        }
        await refresh?.value
        await syncEnd.value
        erasure?.endedDropboxSignIn = await dropboxEnd.value
        erasure?.endedSeerrSession = await seerrEnd.value
        deadline.cancel()

        erasure?.leftovers = Self.eraseDevice()
        // iOS keeps the chosen icon itself, not in the settings.
        ThemeColor.coral.applyAsAppIcon()
        erasure?.isRunning = false
    }

    /// Erases again what's left, or was written since (by the system, say). Does nothing before `eraseEverything`.
    func eraseLeftovers() {
        guard let erasure, !erasure.isRunning else { return }
        self.erasure?.leftovers = Self.eraseDevice()
    }

    /// Erases the secrets, caches, files, and settings, and returns what couldn't be.
    private static func eraseDevice() -> [Erasure.Leftover] {
        var leftovers: [Erasure.Leftover] = []
        if !SecretStore.eraseAll() { leftovers.append(.secrets) }

        ImageCache.shared.removeAll()
        let caches = [URLSession.shared, TMDBClient.session, IMDbClient.session].map(\.configuration.urlCache) + [URLCache.shared]
        for cache in caches.compactMap(\.self) {
            cache.removeAllCachedResponses()
            // A download that ends after this isn't written either.
            cache.memoryCapacity = 0
            cache.diskCapacity = 0
        }
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        if !eraseFiles() { leftovers.append(.files) }

        // Last: signing out above writes to them. Key by key first, which tells the views that read them.
        let defaults = UserDefaults.standard, domain = Bundle.main.bundleIdentifier ?? "com.mehdi.towatchdb"
        for key in (defaults.persistentDomain(forName: domain) ?? [:]).keys { defaults.removeObject(forKey: key) }
        defaults.removePersistentDomain(forName: domain)
        if defaults.persistentDomain(forName: domain)?.isEmpty == false { leftovers.append(.settings) }
        return leftovers
    }

    /// Empties the app's folders: the library, its kept copies, the sync base, caches, and temporary files.
    private static func eraseFiles() -> Bool {
        #if os(macOS)
        // Without the sandbox these are the user's own folders, shared with every other app.
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil else {
            Log.library.fault("Not sandboxed: the app's files weren't erased")
            return false
        }
        #endif
        let library = URL.libraryDirectory
        // iOS's pictures of the app's screens, for the app switcher. They're the system's, so what it keeps isn't
        // reported.
        _ = StoredFiles.eraseContents(of: [library.appending(path: "SplashBoard/Snapshots")])
        return StoredFiles.eraseContents(of: [
            .applicationSupportDirectory, .cachesDirectory, .documentsDirectory, .temporaryDirectory,
            library.appending(path: "Cookies"), library.appending(path: "HTTPStorages"),
            library.appending(path: "Saved Application State"),
        ]).isEmpty
    }
}
