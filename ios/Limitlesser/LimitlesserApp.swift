import SwiftUI

@main
struct LimitlesserApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(\.locale, model.appLanguage.locale)
                .modelContainer(model.container)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        LibraryView()
            .task {
                await model.start()
                #if DEBUG
                    await E2EScenario.runIfRequested(model: model)
                #endif
            }
    }
}
