import AppIntents
import SwiftUI

@main
struct MainApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(model)
                .onChange(of: phase, initial: true) { _, phase in
                    switch phase {
                    case .active: model.becameActive()
                    case .background: model.enteredBackground()
                    default: break
                    }
                }
        }
    }
}

/// For the Action button, Shortcuts and Siri. Opens the app and starts once the drive is ready.
struct StartBackupIntent: AppIntent {
    static let title: LocalizedStringResource = "Back Up Photos to Drive"
    static let description = IntentDescription("Opens the app and copies new photos to your drive.")
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult {
        AppModel.shared.startWhenReady = true
        await AppModel.shared.scanIfPossible()
        return .result()
    }
}
