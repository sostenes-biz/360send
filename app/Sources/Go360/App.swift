import SwiftUI

@main
struct Go360App: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("360send") {
            ContentView()
                .environmentObject(model)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Verificar atualizações…") {
                    model.checkForUpdates(userInitiated: true)
                }
            }
        }
    }
}
