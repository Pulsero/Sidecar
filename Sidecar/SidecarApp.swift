import AppKit
import SwiftUI

@main
enum SidecarMain {
    static func main() {
        if CommandLine.arguments.contains("--self-check") {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let code = await AcceptanceCheck.run()
                exit(code)
            }
            dispatchMain()
        }
        SidecarApp.main()
    }
}

struct SidecarApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
