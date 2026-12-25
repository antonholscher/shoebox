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
    private var movedBefore: Int64 = 0
    private let onChange: (Status) -> Void
    /// Returns whether the work is being stopped. If not, it carries on in the app.
    private let onExpire: () -> Bool

    init(title: String, onChange: @escaping (Status) -> Void, onExpire: @escaping () -> Bool) {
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
        task.progress.totalUnitCount = Self.units
        task.expirationHandler = { @Sendable [weak self] in
            Task { @MainActor in
                Diagnostics.log("background: ended by iOS or the user")
                guard let self else { return }
                self.status = .unavailable
                if self.onExpire() {
                    // The work now closes its files and calls finish. iOS allows only a few seconds for that.
                    try? await Task.sleep(for: .seconds(3))
                }
                self.finish(success: false)
            }
        }
        status = .granted
    }

    private static let units: Int64 = 1_000_000_000_000

    /// iOS ends work whose progress stands still, so the count rises whenever data has moved, even when
    /// the fraction barely does.
    func update(fraction: Double, moved: Int64, subtitle: String) {
        guard let task else { return }
        let before = task.progress.completedUnitCount
        let now = max(Int64(fraction * Double(Self.units)), moved > movedBefore ? before + 1 : before)
        task.progress.completedUnitCount = min(now, Self.units - 1)
        movedBefore = moved
        task.updateTitle(task.title, subtitle: subtitle)
    }

    func finish(success: Bool) {
        guard outcome == nil else { return }
        outcome = success
        if success, let task { task.progress.completedUnitCount = task.progress.totalUnitCount }
        task?.setTaskCompleted(success: success)
        task = nil
    }
}
