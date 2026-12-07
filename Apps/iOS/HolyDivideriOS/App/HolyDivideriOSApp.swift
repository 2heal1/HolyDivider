import SwiftUI

@main
struct HolyDivideriOSApp: App {
    @State private var appModel = iOSAppViewModel()

    var body: some Scene {
        WindowGroup {
            iOSConsoleView(appModel: appModel)
        }
    }
}
