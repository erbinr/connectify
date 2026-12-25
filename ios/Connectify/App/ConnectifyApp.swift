import SwiftUI

@main
struct ConnectifyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var session = AppSession()
    @State private var lock = AppLock()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .environment(lock)
                .task {
                    Push.shared.attach(session)
                    await session.start()
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        lock.cameBack()
                        Task { await session.setActive(true) }
                    case .background:
                        lock.wentAway()
                        Task { await session.setActive(false) }
                    default:
                        break
                    }
                }
        }
    }
}
