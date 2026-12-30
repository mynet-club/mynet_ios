import SwiftUI
import UIKit

@main
struct GnbIosApp: App {
    @Environment(\.scenePhase) private var phase

    init() {
        AlbumBackup.shared.register()
        UITextView.appearance().backgroundColor = .clear
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .onChange(of: phase) { next in
            switch next {
            case .background: MynetAgentSetBackground(1)
            case .active: MynetAgentSetBackground(0)
                Task { _ = await AlbumBackup.shared.run() }
            default: break
            }
        }
    }
}
