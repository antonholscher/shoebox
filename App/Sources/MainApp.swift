import AppIntents
import SwiftUI

@main
struct MainApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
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

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.tab) {
            Tab("Backup", systemImage: "externaldrive", value: AppModel.Screen.backup) { HomeView() }
            Tab("Memories", systemImage: "photo.stack", value: AppModel.Screen.memories) { MemoriesView() }
        }
        .fileImporter(isPresented: $model.isPicking, allowedContentTypes: [.folder]) { result in
            Task { await model.pick(result) }
        }
        .alert("Something went wrong", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") {}
        } message: { Text(model.alert ?? "") }
    }
}

/// For the Action button, Shortcuts and Siri. Opens the app and starts once the drive is ready.
struct StartBackupIntent: AppIntent {
    static let title: LocalizedStringResource = "Back Up Photos to Drive"
    static let description = IntentDescription("Opens the app and copies new photos to your drive.")
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult {
        await AppModel.shared.requestBackup()
        return .result()
    }
}
