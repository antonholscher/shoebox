import BackgroundTasks
import Foundation

/// Asks iOS to let a running backup continue after the user leaves the app.
///
/// The backup never depends on this. It starts right away in the app, and if iOS grants the request it
/// carries on in the background with a progress display. If not, the user is told to keep the app open.
@MainActor
final class BackgroundLease {
    enum Status: Equatable { case waiting, granted, unavailable }

    private(set) var status: Status = .waiting { didSet { onChange(status) } }
    private var task: BGContinuedProcessingTask?
    private var outcome: Bool?
    private let onChange: (Status) -> Void
    private let onExpire: () -> Void

    init(title: String, onChange: @escaping (Status) -> Void, onExpire: @escaping () -> Void) {
        self.onChange = onChange
        self.onExpire = onExpire
        let id = (Bundle.main.bundleIdentifier ?? "") + ".backup." + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else { return }
            nonisolated(unsafe) let granted = task
            MainActor.assumeIsolated {
                guard let self else { granted.setTaskCompleted(success: true); return }
                self.begin(granted)
            }
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: "Starting")
        request.strategy = .fail
        guard registered else { refuse("identifier not permitted"); return }
        do { try BGTaskScheduler.shared.submit(request) } catch { refuse(Diagnostics.code(error)) }
        // On some phones iOS accepts the request but never starts it.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, status == .waiting, outcome == nil else { return }
            refuse("never started")
        }
    }

    private func refuse(_ reason: String) {
        Diagnostics.log("background: unavailable (\(reason))")
        status = .unavailable
    }

    private func begin(_ task: BGContinuedProcessingTask) {
        if let outcome { task.setTaskCompleted(success: outcome); return }
        Diagnostics.log("background: granted")
        self.task = task
        task.progress.totalUnitCount = 1_000_000
        task.expirationHandler = { @Sendable [weak self] in
            Task { @MainActor in
                Diagnostics.log("background: ended by iOS or the user")
                guard let self else { return }
                self.task?.setTaskCompleted(success: false)
                self.task = nil
                self.outcome = false
                self.status = .unavailable
                self.onExpire()
            }
        }
        status = .granted
    }

    func update(fraction: Double, subtitle: String) {
        guard let task else { return }
        task.progress.completedUnitCount = Int64(min(0.999_999, fraction) * 1_000_000)
        task.updateTitle(task.title, subtitle: subtitle)
    }

    func finish(success: Bool) {
        outcome = success
        if success, let task { task.progress.completedUnitCount = task.progress.totalUnitCount }
        task?.setTaskCompleted(success: success)
        task = nil
    }
}
