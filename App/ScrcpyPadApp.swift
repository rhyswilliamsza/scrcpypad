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
            model.isActive = phase == .active
        }
    }
}
