import SwiftUI

@main
struct ScrcpyPadApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            DeviceListView()
                .environment(model)
                .task { await model.discover() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // A Mac keeps the sockets of a window that is not in front.
            model.isActive = Platform.isMac ? phase != .background : phase == .active
        }
    }
}
