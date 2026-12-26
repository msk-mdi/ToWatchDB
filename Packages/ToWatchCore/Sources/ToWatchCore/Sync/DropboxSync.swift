import Foundation
import Observation
import SwiftData

/// Keeps the library in sync with a file in the user's Dropbox, so every device signed in to the same
/// Dropbox account sees the same library. See `LibrarySync` for how changes from both sides are merged.
@Observable @MainActor
public final class DropboxSync {
    /// In the app's folder: Dropbox ▸ Apps ▸ ToWatchDB.
    public static let path = "/ToWatchDB Library.json"

    /// Where the sign-in (Dropbox's refresh token) is kept: the app's secret store.
    public struct Vault: Sendable {
        /// The token, or nil if there's none. Throws when it couldn't be read (a locked iPhone), which isn't
        /// the same as signed out.
        public var read: @Sendable () throws -> String?
        public var save: @Sendable (String) -> Bool
        /// Whether the token is gone.
        public var delete: @Sendable () -> Bool

        public init(read: @escaping @Sendable () throws -> String?, save: @escaping @Sendable (String) -> Bool,
                    delete: @escaping @Sendable () -> Bool) {
            self.read = read
            self.save = save
            self.delete = delete
        }
    }

    public let client: DropboxClient?
    private let vault: Vault
    /// What a sync remembers between launches. Not observed: only the properties that write to it are.
    @ObservationIgnored private let defaults: UserDefaults
    /// The library as of the last sync, so the next one can tell what changed on each side.
    private let baseURL: URL
    /// Where the library is copied before a merge deletes a large part of it (`LibraryCopies`).
    private let copiesURL: URL

    public private(set) var isConnected = false
    public private(set) var isSyncing = false
    public private(set) var lastError: String?

    public private(set) var accountEmail: String? {
        didSet { defaults.set(accountEmail, forKey: "dropboxAccount") }
    }

    public private(set) var lastSynced: Date? {
        didSet { defaults.set(lastSynced, forKey: "dropboxLastSynced") }
    }

    /// The library version the last sync uploaded or found already in Dropbox. A save after it needs a sync.
    public private(set) var syncedVersion: Int?

    /// The Dropbox revision the base snapshot matches. While the file is still at it, a sync with no local
    /// changes has nothing to do, and one with changes can merge with the base instead of downloading.
    @ObservationIgnored private var syncedRev: String? {
        didSet { defaults.set(syncedRev, forKey: "dropboxSyncedRev") }
    }
    /// Whether a save since the last sync hasn't reached Dropbox, kept across launches. Without it every launch
    /// ran a full sync (snapshotting the whole library) even when nothing had changed. Unknown (an update from a
    /// version without it) counts as yes.
    @ObservationIgnored private var hasUnsyncedEdits: Bool {
        didSet { defaults.set(hasUnsyncedEdits, forKey: "dropboxHasUnsyncedEdits") }
    }
    /// The sign-in couldn't be read when checked (a locked iPhone), so it's checked again before each sync.
    @ObservationIgnored private var isConnectionUnknown = false

    /// `client` is nil when the build has no Dropbox app key. Tests pass their own defaults, base file, and
    /// copies folder.
    public init(client: DropboxClient?, vault: Vault, defaults: UserDefaults = .standard,
                baseURL: URL = DropboxSync.defaultBaseURL, copiesURL: URL = LibraryCopies.defaultFolder) {
        self.client = client
        self.vault = vault
        self.defaults = defaults
        self.baseURL = baseURL
        self.copiesURL = copiesURL
        accountEmail = defaults.string(forKey: "dropboxAccount")
        lastSynced = defaults.object(forKey: "dropboxLastSynced") as? Date
        syncedRev = defaults.string(forKey: "dropboxSyncedRev")
        hasUnsyncedEdits = defaults.object(forKey: "dropboxHasUnsyncedEdits") as? Bool ?? true
        checkConnection()
        // Nothing saved since the last sync: the library as launched (version 0) is what Dropbox holds.
        if !hasUnsyncedEdits, syncedRev != nil { syncedVersion = 0 }
    }

    /// Called on every save of the library. `version` is the library's version after it.
    ///
    /// `refreshOnly`: the save holds only TMDB and IMDb data a refresh fetched. A sync then snapshotted, encoded,
    /// and compared the whole library (about 2 s per 300 shows) only to find nothing to upload: the file is for
    /// what the user owns, and each device refreshes the rest itself. Synced right before it, the library counts
    /// as synced after it; what it changed goes along with the next upload.
    public func noteSave(version: Int, refreshOnly: Bool = false) {
        if refreshOnly, !hasUnsyncedEdits, !isSyncing, syncedVersion == version - 1 {
            syncedVersion = version
            return
        }
        if !hasUnsyncedEdits { hasUnsyncedEdits = true }
    }

    /// Reads the sign-in again if it couldn't be read before. Called before syncing.
    public func checkConnectionIfNeeded() {
        if isConnectionUnknown { checkConnection() }
    }

    private func checkConnection() {
        do {
            isConnected = try vault.read() != nil
            isConnectionUnknown = false
        } catch {
            isConnectionUnknown = true
        }
    }

    @ObservationIgnored private var accessToken: (value: String, expires: Date)?
    /// A sync asked for while one was running; it runs right after, so a change made meanwhile isn't missed.
    @ObservationIgnored private var needsAnotherPass = false
    /// Bumped by connecting and disconnecting. A sync started under an older session stops at its next step:
    /// it mustn't upload one account's library with another's token, or report "signed out" after the user
    /// disconnected on purpose.
    @ObservationIgnored private var session = 0

    // MARK: Connecting

    /// Signs in with Dropbox in a web sheet. `authenticate` presents it and returns the redirect URL, or throws
    /// `CancellationError` when the user closes it.
    public func connect(authenticate: (URL, String) async throws -> URL) async {
        guard let client else {
            lastError = DropboxError.notConfigured.localizedDescription
            return
        }
        let started = session
        do {
            let verifier = DropboxClient.makeVerifier()
            let callback = try await authenticate(client.authorizeURL(verifier: verifier), client.callbackScheme)
            let tokens = try await client.exchange(code: client.code(fromCallback: callback), verifier: verifier)
            guard let refreshToken = tokens.refreshToken else {
                throw DropboxError.signInFailed("Dropbox didn't grant offline access.")
            }
            // Disconnected while signing in (everything the app stored was erased, say): saving the sign-in would
            // bring it back.
            guard session == started else {
                await client.revoke(accessToken: tokens.accessToken)
                throw CancellationError()
            }
            guard vault.save(refreshToken) else {
                throw DropboxError.signInFailed("The sign-in couldn't be saved on this device.")
            }
            session += 1
            accessToken = (tokens.accessToken, .now.addingTimeInterval(tokens.expiresIn - 60))
            // A different account's file has nothing to do with the last one's.
            try? FileManager.default.removeItem(at: baseURL)
            syncedRev = nil
            lastSynced = nil
            syncedVersion = nil
            lastError = nil
            isConnectionUnknown = false
            isConnected = true
            let signIn = session
            let email = try? await client.accountEmail(accessToken: tokens.accessToken)
            // Disconnected (or signed in again) meanwhile: the email belongs to a sign-in that's gone.
            if session == signIn { accountEmail = email }
        } catch {
            // Closing the sign-in sheet isn't an error worth showing.
            if error is CancellationError { return }
            lastError = error.localizedDescription
        }
    }

    /// Signs out and forgets the sync state. The library on this device and the file in Dropbox stay.
    /// The task returned ends the sign-in on Dropbox's side, and says whether that worked (or there was none).
    @discardableResult
    public func disconnect() -> Task<Bool, Never> {
        session += 1
        var revocation = Task { true }
        // Revoke even without a current access token (one is minted from the refresh token), or the device's
        // sign-in would stay valid on Dropbox's side.
        if let client {
            let token = accessToken?.value, stored = Result { try vault.read() }
            revocation = Task {
                if let token { return await client.revoke(accessToken: token) }
                guard case let .success(refreshToken) = stored else { return false }
                guard let refreshToken else { return true }
                do { return await client.revoke(accessToken: try await client.refresh(refreshToken).accessToken) } catch DropboxError.signedOut {
                    return true // Already revoked.
                } catch { return false }
            }
        }
        let isForgotten = vault.delete()
        try? FileManager.default.removeItem(at: baseURL)
        syncedRev = nil
        isConnectionUnknown = false
        accessToken = nil
        accountEmail = nil
        lastSynced = nil
        // Left on the device, the sign-in was found at the next launch and syncing started again.
        lastError = isForgotten ? nil : "The Dropbox sign-in couldn't be removed from this device, so sync may turn back on when the app restarts."
        syncedVersion = nil
        isConnected = false
        return revocation
    }

    // MARK: Syncing

    /// Downloads the file, merges it with the library, and uploads the result if it changed.
    /// `library` must be read fresh after each await; `version` is the library's current save count.
    public func sync(library: @escaping () -> LibraryService, version: @escaping () -> Int) async {
        checkConnectionIfNeeded()
        guard isConnected, let client else { return }
        guard !isSyncing else {
            needsAnotherPass = true
            return
        }
        isSyncing = true
        defer { endSync() }
        repeat {
            needsAnotherPass = false
            await syncOnce(client: client, library: library, version: version)
        } while needsAnotherPass && isConnected && lastError == nil
    }

    /// Waits for the sync in progress, if any, without starting one. Returns at once if there is none, and as
    /// soon as the waiting task is cancelled (quitting); the sync itself goes on.
    public func waitForSync() async {
        guard isSyncing else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Cancelled before the wait was registered: don't wait at all.
                if isSyncing, !Task.isCancelled { syncWaiters[id] = continuation } else { continuation.resume() }
            }
        } onCancel: {
            Task { @MainActor in self.syncWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    /// Tasks waiting in `waitForSync`, resumed when the sync ends.
    @ObservationIgnored private var syncWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private func endSync() {
        isSyncing = false
        let waiters = syncWaiters
        syncWaiters = [:]
        for waiter in waiters.values { waiter.resume() }
    }

    private func syncOnce(client: DropboxClient, library: () -> LibraryService, version: () -> Int) async {
        let session = session
        /// Throws if the user connected or disconnected since this sync started.
        func checkSession() throws { if session != self.session { throw CancellationError() } }
        /// Whether this sync already copied the library (see below): once, however many times it merges again.
        var isCopied = false
        // A conflict means another device uploaded between our download and upload: merge again with its file.
        for attempt in 1...3 {
            do {
                // Most syncs (each time the app comes to the front) find nothing new on either side. Checking the
                // revision skips downloading, decoding and snapshotting the whole library for those.
                /// The base, when Dropbox still holds what the last sync uploaded or found.
                var base: DropboxClient.File?
                if attempt == 1, let syncedRev, FileManager.default.fileExists(atPath: baseURL.path(percentEncoded: false)),
                   try await authorized(session, { try await client.revision(path: Self.path, accessToken: $0) }) == syncedRev {
                    try checkSession()
                    if syncedVersion == version() {
                        Log.sync.info("Nothing to sync: the file and the library are as last synced")
                        hasUnsyncedEdits = false
                        lastSynced = .now
                        lastError = nil
                        return
                    }
                    // Read only now, and off the main thread: it's the whole library, and most syncs return above.
                    base = try await Self.offMain { [baseURL] in Self.loadBaseData(from: baseURL) }
                        .map { DropboxClient.File(data: $0, rev: syncedRev) }
                    try checkSession()
                }
                let isBase = base != nil
                let file = if let base { base } else {
                    try await authorized(session) { try await client.download(path: Self.path, accessToken: $0) }
                }
                try checkSession()
                // Decoding, merging, and encoding the whole library took about a second on the main thread,
                // which froze scrolling after launch. Only reading and writing the models stays on it.
                let remote = try await Self.offMain { try file.map { try BackupCoding.decode($0.data) } }

                var (local, localVersion) = try await snapshot(library: library, version: version)
                // With the file still the base, merging gives back this device's library: skip merging and
                // applying it. Unless the base isn't usable (a lost library), which merges as a first sync.
                if let remote, !(isBase && LibrarySync.usableBase(remote, local: local) != nil) {
                    // Read once, not per pass: it's the whole library, and it changes only after the merge. When the
                    // file is the base, it's what was just decoded.
                    let savedBase: LibraryBackup? = isBase ? remote : try await Self.offMain { [baseURL] in Self.loadBase(from: baseURL) }
                    for pass in 1... {
                        try Task.checkCancellation()
                        if pass > Self.maxPasses { throw LibraryKeptChanging() }
                        // Which titles the merge changes is worked out here too, so applying it writes only those.
                        let (merged, changes, deleted) = try await Self.offMain { [local] in
                            let base = LibrarySync.usableBase(savedBase, local: local)
                            let merged = LibrarySync.merge(decodedBase: base, local: local, decodedRemote: remote)
                            return (merged, LibrarySync.changes(from: local, to: merged), LibraryCopies.deletedTitles(from: local, to: merged))
                        }
                        try checkSession()
                        // The merge deletes what other devices deleted. When that's a large part of the library
                        // (a device emptied by mistake looks the same), the library is copied first, and the
                        // sync fails rather than delete it without a copy. Before the version check below, so
                        // nothing awaits between that check and applying.
                        if !isCopied, LibraryCopies.isLargeDeletion(deleted, of: local.movies.count + local.shows.count) {
                            Log.sync.info("The merge deletes \(deleted, privacy: .public) titles here; copying the library first")
                            try await Self.offMain { [local, copiesURL] in _ = try LibraryCopies.save(local, in: copiesURL) }
                            isCopied = true
                            try checkSession()
                        }
                        let service = library()
                        // A batch (a list import, a refresh) changes models and saves only when it's done, so its
                        // changes aren't in `local` (a snapshot of what's saved) and applying would delete or
                        // undo them. Save them, which counts as an edit below.
                        if service.context.hasChanges { try service.commit() }
                        // An edit saved since the snapshot isn't in `local`; applying would undo it, so merge again.
                        guard version() == localVersion else {
                            (local, localVersion) = try await snapshot(library: library, version: version)
                            continue
                        }
                        Log.sync.info("Merged the file: \(changes.movies.count, privacy: .public) movies and \(changes.shows.count, privacy: .public) shows changed here")
                        // In slices, saving each (one save, one version), so a first sync doesn't hold the main thread.
                        let applied = try await service.applySyncedBackupInSlices(merged, changes: changes) { saves in
                            version() == localVersion + saves
                        }
                        // An edit landed between slices: the slices saved hold the merge, so merging again with
                        // the edit is safe; applying on would have undone it. The base is only saved after a whole apply.
                        guard let applied else {
                            (local, localVersion) = try await snapshot(library: library, version: version)
                            continue
                        }
                        if applied {
                            (local, localVersion) = try await snapshot(library: library, version: version)
                        }
                        break
                    }
                    // The library now holds everything in this file, so the file is the new common ancestor. With
                    // the old base, a retry after a conflict (or the next sync after a failed upload) took what
                    // this merge brought in for edits made here, and overwrote newer edits from other devices.
                    try checkSession()
                    if let file, !isBase { try await saveBase(file.data, rev: file.rev, session: session) }
                }
                let snapshotVersion = localVersion
                // Encoded only to upload: a sync that finds the same library (after a refresh, say) leaves the base
                // as it is, since it already holds the file at `file.rev`, saved above or by an earlier sync.
                let data = try await Self.offMain { [local] in
                    remote.map { LibrarySync.sameContent($0, local) } ?? false
                        ? nil : try BackupCoding.compressed(BackupCoding.compactEncoder.encode(local))
                }
                if let data {
                    Log.sync.info("Uploading the library (\(data.count / 1024, privacy: .public) KB)")
                    try checkSession()
                    let rev = try await authorized(session) {
                        try await client.upload(data, path: Self.path, replacing: file?.rev, accessToken: $0)
                    }
                    try checkSession()
                    try await saveBase(data, rev: rev, session: session)
                }
                syncedVersion = snapshotVersion
                if snapshotVersion == version() { hasUnsyncedEdits = false }
                Log.sync.info("Synced\(data != nil ? "" : " (the file already matched)", privacy: .public)")
                lastSynced = .now
                lastError = nil
                return
            } catch where session != self.session {
                return // Connected or disconnected meanwhile: this sync's results belong to the old session.
            } catch DropboxError.conflict where attempt < 3 {
                Log.sync.info("Another device uploaded first; merging with its file (attempt \(attempt, privacy: .public))")
                continue
            } catch DropboxError.rateLimited where attempt < 3 {
                Log.sync.info("Dropbox is rate limiting; trying again (attempt \(attempt, privacy: .public))")
                // "Sync will try again later": wait a little and try again before saying so.
                do { try await Task.sleep(for: .seconds(5 * attempt)) } catch { return }
                continue
            } catch DropboxError.secretsUnavailable {
                Log.sync.error("The Dropbox sign-in couldn't be read")
                lastError = DropboxError.secretsUnavailable.localizedDescription
                return
            } catch DropboxError.signedOut {
                Log.sync.error("Dropbox signed this device out")
                disconnect()
                lastError = DropboxError.signedOut.localizedDescription
                return
            } catch is CancellationError {
                return
            } catch is LibraryKeptChanging {
                Log.sync.info("Saves kept landing during the sync; leaving them for the next one")
                // Not again right away, which would be the same race: the edits stay unsynced (`syncedVersion`
                // is behind), so the next save, activation, or quit syncs them.
                needsAnotherPass = false
                return
            } catch {
                Log.sync.error("Sync failed: \(error.localizedDescription, privacy: .public)")
                lastError = error.localizedDescription
                return
            }
        }
    }

    /// The library as saved, with its version. Snapshotting walks every title and episode, so it runs off the
    /// main thread with a context of its own. A save landing meanwhile could leave it half old, half new, so
    /// it's taken again then.
    private func snapshot(library: () -> LibraryService, version: () -> Int) async throws -> (LibraryBackup, Int) {
        for _ in 1...Self.maxPasses {
            // Saves can keep landing (a list import), and quitting waits for the sync only so long.
            try Task.checkCancellation()
            let snapshotVersion = version()
            let container = library().context.container
            let backup = try await Self.offMain { try LibraryService.makeBackup(in: ModelContext(container)) }
            if version() == snapshotVersion { return (backup, snapshotVersion) }
        }
        throw LibraryKeptChanging()
    }

    /// How many times a snapshot or merge starts over because a save landed meanwhile. Each pass reads the whole
    /// library (about 2 s for 300 shows), and nothing else cancels a sync: edits saved faster than that kept it
    /// going, with the launch refresh waiting on it.
    private static let maxPasses = 5

    /// Saves kept landing during a sync. It stops without an error, leaving them for the next sync.
    private struct LibraryKeptChanging: Error {}

    /// Runs a request with a valid access token, refreshing it first if it expired. The token is checked to
    /// belong to `session`, since getting one can wait on the network.
    @discardableResult
    private func authorized<T>(_ session: Int, _ request: (String) async throws -> T) async throws -> T {
        func token() async throws -> String {
            let token = try await validAccessToken()
            guard session == self.session else { throw CancellationError() }
            return token
        }
        do {
            return try await request(try await token())
        } catch DropboxError.expiredAccessToken {
            accessToken = nil
            return try await request(try await token())
        }
    }

    private func validAccessToken() async throws -> String {
        if let accessToken, accessToken.expires > .now { return accessToken.value }
        let session = session
        let refreshToken: String?
        do { refreshToken = try vault.read() } catch { throw DropboxError.secretsUnavailable }
        guard let client, let refreshToken else { throw DropboxError.signedOut }
        let tokens = try await client.refresh(refreshToken)
        // Connecting or disconnecting meanwhile: this token is for the old sign-in, and caching it would let the
        // next sync upload to that account.
        guard session == self.session else { throw CancellationError() }
        accessToken = (tokens.accessToken, .now.addingTimeInterval(tokens.expiresIn - 60))
        return tokens.accessToken
    }

    // MARK: Base snapshot

    /// Where the app keeps the base.
    public nonisolated static var defaultBaseURL: URL {
        URL.applicationSupportDirectory.appending(path: "Dropbox Sync Base.json")
    }

    /// Runs pure data work on a background thread.
    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }

    /// Makes the next sync a first sync, which brings the file's library in rather than merging against the last
    /// sync: for a library that was lost, every title would look deleted here and be deleted on every device.
    public nonisolated static func forgetBase(at baseURL: URL = defaultBaseURL, defaults: UserDefaults = .standard) {
        try? FileManager.default.removeItem(at: baseURL)
        defaults.removeObject(forKey: "dropboxSyncedRev")
    }

    private nonisolated static func loadBaseData(from url: URL) -> Data? { try? Data(contentsOf: url) }

    private nonisolated static func loadBase(from url: URL) -> LibraryBackup? {
        loadBaseData(from: url).flatMap { try? BackupCoding.decode($0) }
    }

    /// `rev` is the Dropbox revision whose content `data` matches. Written off the main thread: it's the whole
    /// library. Throws `CancellationError`, leaving no base, if the user connected or disconnected meanwhile.
    private func saveBase(_ data: Data, rev: String?, session: Int) async throws {
        let written = try await Self.offMain { [baseURL] in
            try? FileManager.default.createDirectory(at: baseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? data.write(to: baseURL, options: .atomic)) != nil { return true }
            // Not the last sync's base left in its place (a full disk): the next sync would merge against a library
            // older than the file it just took in, and undo other devices' newer edits. Without one it merges as a
            // first sync, which deletes nothing.
            try? FileManager.default.removeItem(at: baseURL)
            return false
        }
        guard session == self.session else {
            // Disconnecting removed the base before this write landed; it belongs to the old sign-in.
            try? FileManager.default.removeItem(at: baseURL)
            throw CancellationError()
        }
        syncedRev = written ? rev : nil
    }
}
