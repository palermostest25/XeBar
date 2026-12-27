import SwiftUI
import XeBarCore
import XeBarSystem
import XeBarUI

@main
struct XeBarApp: App {
    @State private var model: AppModel

    init() {
        if CommandLine.arguments.contains("--check-helper") { Self.checkHelper() }
        let model = AppModel()
        _model = State(initialValue: model)
        if CommandLine.arguments.contains("--simulate") { model.startSimulation(.mod) } else { model.start() }
    }

    /// Used by the install command: asks the helper to look at this Mac, prints what it found and quits. Changes nothing.
    private static func checkHelper() -> Never {
        Task.detached {
            do {
                guard case .inspection(let i) = try await HelperClient().send(.inspect) else { exit(1) }
                print("The helper is working. macOS \(i.host.osVersion), \(i.host.partitions.count) possible boot partitions.")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }

    var body: some Scene {
        MenuBarExtra { PopoverView(model: model) } label: { MenuBarIcon(status: model.status, busy: model.isBusy) }
            .menuBarExtraStyle(.window)
        Settings { SettingsView(model: model) }
    }
}
