import SwiftUI
import XeBarUI

@main
struct XeBarApp: App {
    @State private var model: AppModel

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        if CommandLine.arguments.contains("--simulate") { model.startSimulation(.mod) } else { model.start() }
    }

    var body: some Scene {
        MenuBarExtra { PopoverView(model: model) } label: { MenuBarIcon(status: model.status, busy: model.isBusy) }
            .menuBarExtraStyle(.window)
        Settings { SettingsView(model: model) }
    }
}
