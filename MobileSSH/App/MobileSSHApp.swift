import SwiftUI
import SwiftData

@main
struct MobileSSHApp: App {
    let modelContainer: ModelContainer
    @StateObject private var appLock = AppLockController()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        SnippetStore.seedIfNeeded()
        do {
            let schema = Schema([SSHHost.self])
            let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
            modelContainer = try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            // The lock screen is NOT an overlay here — AppLockController puts it in
            // its own window so it also covers the fullScreenCover terminal.
            HostListView()
                .modelContainer(modelContainer)
                .onAppear { appLock.syncLockWindow() }
            .preferredColorScheme(.dark)
            .tint(AppTheme.green)
        }
        .onChange(of: scenePhase) { _, phase in
            appLock.handleScenePhase(phase)
        }
    }
}
