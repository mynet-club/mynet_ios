import SwiftUI
import UIKit

@main
struct GnbIosApp: App {
    init() {
        UITextView.appearance().backgroundColor = .clear
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
