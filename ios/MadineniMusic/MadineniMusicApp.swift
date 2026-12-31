import SwiftUI

@main
@MainActor
struct MadineniMusicApp: App {
    @StateObject private var library = MusicLibrary()
    @StateObject private var player = MusicPlayer()
    @StateObject private var account = UserAccount()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(account)
                // Restore the session at launch, not only when the Account tab opens.
                .task {
                    account.library = library
                    await account.restore(serverText: library.serverText)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await account.refreshSession() } }
                }
                // Covers sign-out, deletion and a session ended by the server.
                .onChange(of: account.user?.id) { previous, id in
                    if previous != nil && id == nil { player.clear() }
                }
                .onChange(of: player.recentSongs.first?.id) { _, id in
                    if let id { Task { await library.recordPlay(id) } }
                }
                .preferredColorScheme(.dark)
                .tint(Color(red: 0.79, green: 0.47, blue: 0.27))
        }
    }
}
