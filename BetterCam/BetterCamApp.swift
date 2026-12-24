import SwiftUI

@main
struct BetterCamApp: App {
    init() {
        if ProcessInfo.processInfo.arguments.contains("-uiTesting"), let id = Bundle.main.bundleIdentifier {
            // Tests start from the default settings.
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        Log.shared.write("BetterCam started on iOS \(UIDevice.current.systemVersion)")
    }

    var body: some Scene {
        WindowGroup { CameraScreen() }
    }
}
