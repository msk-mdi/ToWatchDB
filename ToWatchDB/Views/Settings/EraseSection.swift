import SwiftUI

/// Erase All Data in Settings. Deleting an iPhone app leaves its Keychain items, so reinstalling it found the Dropbox
/// sign-in and downloaded the library again.
struct EraseSection: View {
    @Environment(AppState.self) private var appState
    @State private var isConfirming = false

    var body: some View {
        // A sample-data run must not touch the real library.
        if !SharedLibrary.isInMemory {
            Section {
                Button("Erase All Data…", role: .destructive) { isConfirming = true }
                    .alert("Erase everything on this device?", isPresented: $isConfirming) {
                        Button("Erase All Data", role: .destructive) { Task { await appState.eraseEverything() } }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(Self.explanation(isDropboxConnected: appState.dropbox.isConnected))
                    }
            } header: {
                Text("Erase")
            } footer: {
                Text("Removes everything ToWatchDB stored on this device, sign-ins included. Do this before deleting the app: \(Self.keptByDeleting)")
            }
        }
    }

    private static var keptByDeleting: String {
        #if os(iOS)
        "iOS keeps an app's saved sign-ins when it's deleted, so installing it again would bring your library back from Dropbox."
        #else
        "macOS keeps an app's data when it's moved to the Trash."
        #endif
    }

    private static func explanation(isDropboxConnected: Bool) -> String {
        """
        Erased: your library and its kept copies, watch history, ratings, notes, settings, downloaded images, and your \
        TMDB, OMDb, Dropbox, and Seerr sign-ins. This can't be undone.

        Not erased: the library file in your Dropbox (Apps ▸ ToWatchDB), your other devices, requests on your Seerr \
        server, and files you exported.
        """ + (isDropboxConnected ? "" : "\n\nDropbox isn't connected, so export a backup first if you want to keep your library.")
    }
}

extension View {
    /// Shows `ErasedView` instead once Erase All Data was confirmed. Every scene's root has it.
    func replacedOnceErased(_ appState: AppState) -> some View {
        modifier(ReplacedOnceErased(appState: appState))
    }
}

private struct ReplacedOnceErased: ViewModifier {
    let appState: AppState

    func body(content: Content) -> some View {
        if let erasure = appState.erasure { ErasedView(erasure: erasure) } else { content }
    }
}

/// The only screen after Erase All Data: what happened, and what to do next.
private struct ErasedView: View {
    @Environment(AppState.self) private var appState
    let erasure: Erasure

    var body: some View {
        if erasure.isRunning {
            ProgressView("Erasing…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                if erasure.leftovers.isEmpty {
                    Label("Everything Is Erased", systemImage: "checkmark.circle")
                } else {
                    Label("Not Everything Was Erased", systemImage: "exclamationmark.triangle")
                }
            } description: {
                VStack(spacing: 12) {
                    ForEach(erasure.leftovers, id: \.self) { Text(Self.explanation($0)) }
                    if erasure.leftovers.isEmpty { Text(Self.nextStep) }
                    if !erasure.endedDropboxSignIn {
                        Text("Dropbox couldn't be told to end this device's sign-in. It's gone from here; to end it there too, remove ToWatchDB in Dropbox ▸ Settings ▸ Connected apps, which disconnects your other devices as well.")
                    }
                    if !erasure.endedSeerrSession {
                        Text("Your Seerr server couldn't be told to end the session. It's gone from here, and ends on the server within 30 days.")
                    }
                }
            } actions: {
                if !erasure.leftovers.isEmpty { Button("Try Again") { appState.eraseLeftovers() } }
                #if os(macOS)
                Button("Quit ToWatchDB") { NSApp.terminate(nil) }
                #endif
            }
        }
    }

    private static var nextStep: String {
        #if os(iOS)
        "You can delete ToWatchDB from the Home Screen now. If you'd rather keep it, close it in the app switcher first: it opens again like new."
        #else
        "Quit ToWatchDB, then move it to the Trash. If you'd rather keep it, it opens again like new."
        #endif
    }

    private static func explanation(_ leftover: Erasure.Leftover) -> String {
        switch leftover {
        case .secrets:
            #if os(iOS)
            "Your saved sign-ins couldn't be removed from the Keychain. They would stay after deleting the app, so try again first."
            #else
            "Your saved sign-ins couldn't be removed."
            #endif
        case .settings, .files:
            #if os(iOS)
            "Some \(leftover == .files ? "files" : "settings") couldn't be removed. iOS removes them when you delete the app."
            #else
            "Some \(leftover == .files ? "files" : "settings") couldn't be removed."
            #endif
        }
    }
}
