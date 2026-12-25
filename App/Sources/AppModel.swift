import BackupCore
import Foundation
import Observation
import Photos
import UIKit

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()
    /// Reports of iOS failing on very large deletions start at around ten thousand items.
    static let deletionBatch = 2_000

    enum Activity: Equatable {
        case idle
        case opening
        case scanning(BackupProgress?)
        case backingUp(BackupProgress)
        case checking(BackupProgress?)
        case deleting(done: Int, total: Int)
    }

    struct DeletionResult: Equatable {
        var removed = 0
        var bytes: Int64 = 0
        var message: String?
    }

    private(set) var photoAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var drive: ConnectedDrive?
    private(set) var plan: BackupPlan?
    private(set) var activity: Activity = .idle
    private(set) var report: BackupReport?
    private(set) var review: DeletionReview?
    private(set) var deletion: DeletionResult?
    private(set) var background: BackgroundLease.Status = .waiting
    /// After iOS fails to answer a deletion, further ones would hang until the app restarts.
    private(set) var deletionBlocked = false
    /// Why the last look at the drive failed, while the drive is still connected.
    private(set) var scanError: String?
    /// The years the current review covers; nil means all.
    private(set) var reviewedYears: Set<Int>?
    /// The last run was cut short because the app was in the background without permission to go on.
    private(set) var pausedInBackground = false
    var alert: String?
    private var startWhenReady = false
    private var needsRescan = false
    private var wasAway = false
    private var wantsReview = false

    private let library = PhotoLibrary()
    private var stop = StopSignal()
    private var lease: BackgroundLease?
    private var watcher: Task<Void, Never>?
    private var wentToBackground = false
    private var lastHeartbeat = Date.distantPast

    var isBusy: Bool { activity != .idle }
    var hasPhotoAccess: Bool { photoAccess == .authorized }

    // MARK: Getting ready

    func becameActive() {
        // Photos may have been taken or edited in the meantime.
        if wasAway { needsRescan = true; wasAway = false }
        photoAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        watcher?.cancel()
        watcher = Task { [weak self] in
            // iOS does not announce that a drive was plugged in, so look while the app is open.
            while !Task.isCancelled {
                await self?.checkDrive()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func enteredBackground() {
        watcher?.cancel()
        wentToBackground = true
        wasAway = true
        if isBusy { Diagnostics.log("left the app while busy, background=\(background)") }
    }

    func requestPhotoAccess() async {
        photoAccess = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        await scanIfPossible()
    }

    private func checkDrive() async {
        guard !isBusy else { return }
        if let drive {
            let backup = drive.backup
            let connected = await Task.detached { backup.isStillConnected() }.value
            guard !isBusy else { return }
            if !connected {
                Diagnostics.log("drive gone")
                forgetDrive()
            } else if needsRescan, review == nil {
                await scanIfPossible()
            }
        } else {
            guard TestSupport.isActive || DriveAccess.hasPickedBefore else { return }
            let found = TestSupport.isActive
                ? try? await DriveAccess.open(picked: TestSupport.makeDrive())
                : await Task.detached { await DriveAccess.reopen() }.value
            // The user may have picked a drive in the meantime.
            guard !isBusy, drive == nil, let found else { return }
            use(found)
            await scanIfPossible()
        }
    }

    func pick(_ result: Result<URL, any Error>) async {
        while case .scanning = activity {
            stop.stop()
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !isBusy else { return }
        switch result {
        case .failure(let error): alert = error.localizedDescription
        case .success(let url):
            activity = .opening
            do {
                let new = try await Task.detached { try await DriveAccess.open(picked: url) }.value
                activity = .idle
                use(new)
                await scanIfPossible()
            } catch BackupDrive.OpenError.madeByNewerVersion {
                activity = .idle
                alert = "This backup was made by a newer version of the app. Update the app to use it."
            } catch {
                activity = .idle
                Diagnostics.log("open failed: \(Diagnostics.code(error))")
                alert = (error as? DriveAccessError)?.errorDescription ?? "The drive could not be opened. "
                    + "Make sure it is not write-protected. Drives formatted as NTFS can only be read by iPhone; use exFAT."
            }
        }
    }

    private func use(_ new: ConnectedDrive) {
        drive = new
        plan = nil; review = nil; scanError = nil
        Diagnostics.log("drive connected")
    }

    func forgetDrive() {
        drive = nil
        plan = nil; review = nil; scanError = nil
    }

    /// From the Action button, Shortcuts or Siri.
    func requestBackup() async {
        switch activity {
        case .backingUp, .checking, .deleting: return
        case .idle, .opening, .scanning:
            startWhenReady = true
            await scanIfPossible()
        }
    }

    func scanIfPossible() async {
        guard hasPhotoAccess, let drive, !isBusy else { return }
        activity = .scanning(nil)
        scanError = nil
        needsRescan = false
        stop = StopSignal()
        let engine = BackupEngine(source: library, drive: drive.backup), stop = stop
        let started = Date()
        do {
            let report: ProgressHandler = { [weak self] progress in
                Task { @MainActor in
                    if case .scanning = self?.activity { self?.activity = .scanning(progress) }
                }
            }
            let plan = try await Task.detached {
                defer { withExtendedLifetime(drive) {} }
                return try await engine.plan(stop: stop, progress: report)
            }.value
            self.plan = plan
            Diagnostics.log("scan: \(plan.new.count) new, \(plan.alreadyBackedUp.count) known, \(plan.newBytes) bytes, "
                + "estimate=\(plan.isEstimate), \(Int(Date().timeIntervalSince(started))) s")
        } catch is CancellationError {
        } catch {
            Diagnostics.log("scan failed: \(Diagnostics.code(error))")
            let backup = drive.backup
            if await Task.detached(operation: { backup.isStillConnected() }).value {
                // Keep the drive: reopening it by itself would only fail again, over and over.
                plan = nil
                scanError = "The drive is connected but could not be read completely. It may be damaged. Check it on a computer, or use another drive."
            } else {
                forgetDrive()
            }
        }
        activity = .idle
        if startWhenReady, let plan {
            startWhenReady = false
            let verdict = plan.verdict(for: .everything)
            if !plan.new.isEmpty, verdict == .fits || verdict == .unknown { backUp(.everything) }
        }
    }

    // MARK: Backing up

    func backUp(_ scope: BackupScope) {
        guard !isBusy, let drive, let plan else { return }
        let assets = plan.selection(scope)
        guard !assets.isEmpty else { return }
        report = nil; review = nil; deletion = nil
        startWhenReady = false
        pausedInBackground = false
        let limit = if case .oldestFitting(let bytes) = scope { bytes } else { Int64.max }
        background = .waiting
        activity = .backingUp(BackupProgress(phase: .copying, done: 0, total: assets.count, fraction: 0))
        stop = StopSignal()
        let stop = stop
        UIApplication.shared.isIdleTimerDisabled = true
        let lease = BackgroundLease(title: "Copying photos to \(drive.name)",
                                    onChange: { [weak self] in self?.background = $0 }, onExpire: { [weak self] in
                                        // With the app in front, the copy simply carries on.
                                        guard UIApplication.shared.applicationState != .active else { return }
                                        self?.pausedInBackground = true
                                        stop.stop()
                                    })
        self.lease = lease
        background = lease.status
        let engine = BackupEngine(source: library, drive: drive.backup)
        let started = Date()
        Diagnostics.log("backup started: \(assets.count) items")

        let onProgress: ProgressHandler = { [weak self] progress in
            Task { @MainActor in self?.show(progress) }
        }
        Task {
            let result = await Task.detached {
                // Holds on to iOS's permission for the drive until the work is done.
                defer { withExtendedLifetime(drive) {} }
                return await engine.run(assets, limit: limit, stop: stop, progress: onProgress)
            }.value
            let seconds = max(1, Date().timeIntervalSince(started))
            Diagnostics.log("backup ended: copied=\(result.copied) known=\(result.recognized) icloud=\(result.notOnPhone.count) "
                + "failed=\(result.failures.count) incomplete=\(result.incomplete) left=\(result.remaining) stop=\(result.stop.map { "\($0)" } ?? "none") "
                + "\(result.copiedBytes / 1_000_000) MB in \(Int(seconds)) s; \(Diagnostics.deviceState())")
            for reason in Set(result.failures.map(\.reason)) { Diagnostics.log("failure: \(reason)") }
            lease.finish(success: result.stop == nil || result.stop == .reachedLimit)
            self.lease = nil
            UIApplication.shared.isIdleTimerDisabled = false
            report = result
            activity = .idle
            if result.stop == .driveDisconnected { forgetDrive() } else { await scanIfPossible() }
        }
    }

    private func show(_ progress: BackupProgress) {
        guard case .backingUp(let shown) = activity, progress.fraction >= shown.fraction else { return }
        activity = .backingUp(progress)
        lease?.update(fraction: progress.fraction, subtitle: "\(progress.done) of \(progress.total)")
        if Date().timeIntervalSince(lastHeartbeat) > 30 {
            lastHeartbeat = Date()
            Diagnostics.log("running: \(progress.done)/\(progress.total) moved=\(progress.bytesMoved / 1_000_000) MB "
                + "background=\(background) \(Diagnostics.deviceState())")
        }
    }

    func stopWork() {
        startWhenReady = false
        stop.stop()
    }

    // MARK: Freeing space

    func clearReview() {
        wantsReview = false
        guard !isBusy else { return }
        review = nil
    }

    func reviewDeletion(years: Set<Int>?) async {
        guard !isBusy, let drive else { return }
        review = nil; deletion = nil
        wantsReview = true
        reviewedYears = years
        activity = .checking(nil)
        stop = StopSignal()
        let engine = BackupEngine(source: library, drive: drive.backup), stop = stop
        UIApplication.shared.isIdleTimerDisabled = true
        do {
            let report: ProgressHandler = { [weak self] progress in
                Task { @MainActor in
                    if case .checking = self?.activity { self?.activity = .checking(progress) }
                }
            }
            let found = try await Task.detached {
                defer { withExtendedLifetime(drive) {} }
                return try await engine.reviewDeletion(years: years, stop: stop, progress: report)
            }.value
            if wantsReview { review = found }
            Diagnostics.log("review: \(found.ready.count) ready, kept \(found.kept.map { "\($0.key.rawValue)=\($0.value)" }.sorted())")
        } catch is CancellationError {
        } catch {
            Diagnostics.log("review failed: \(Diagnostics.code(error))")
            alert = "The drive could not be read, so nothing was removed. Plug it in again and retry."
        }
        UIApplication.shared.isIdleTimerDisabled = false
        activity = .idle
        // The check may have found copies that must be saved again.
        needsRescan = true
    }

    func deleteReviewed() async {
        guard !isBusy, !deletionBlocked, let drive, let items = review?.ready, !items.isEmpty else { return }
        let engine = BackupEngine(source: library, drive: drive.backup)
        var result = DeletionResult()
        activity = .deleting(done: 0, total: items.count)
        UIApplication.shared.isIdleTimerDisabled = true

        for start in stride(from: 0, to: items.count, by: Self.deletionBatch) {
            // Bursts can straddle a batch edge; the check then keeps them, and a later review offers them.
            let batch = Array(items[start..<min(start + Self.deletionBatch, items.count)])
            var safe: [DeletionReview.Item]
            do {
                // iOS can only ask its question while the app is on screen. The check is repeated if the
                // user left during it, because anything may have happened since.
                repeat {
                    await waitUntilActive()
                    safe = try await Task.detached {
                        defer { withExtendedLifetime(drive) {} }
                        return try await engine.confirmDeletion(batch)
                    }.value
                } while UIApplication.shared.applicationState != .active
            } catch {
                Diagnostics.log("last check failed: \(Diagnostics.code(error))")
                result.message = "The drive was disconnected, so the rest was kept on your iPhone."
                break
            }
            guard !safe.isEmpty else { continue }
            let ids = safe.map(\.summary.id)
            wentToBackground = false
            let began = Date()
            let outcome = await PhotoLibrary.delete(ids)
            // Trust what is left in the library, not only the answer.
            let left = await PhotoLibrary.remaining(of: ids)
            let gone = safe.filter { !left.contains($0.summary.id) }
            result.removed += gone.count
            result.bytes += gone.reduce(0) { $0 + $1.bytes }
            Diagnostics.log("delete \(ids.count): \(outcome), gone=\(gone.count), \(Int(Date().timeIntervalSince(began))) s with prompt")
            activity = .deleting(done: result.removed, total: items.count)

            switch outcome {
            case .deleted: continue
            case .declined:
                result.message = wentToBackground
                    ? "iOS closed the question because the app left the screen. The rest was kept."
                    : "The rest was kept on your iPhone."
            case .noResponse:
                deletionBlocked = true
                result.message = "iOS did not respond. Close the app completely, open it again and retry. "
                    + "Your photos are safe on the drive."
            case .failed(let code):
                result.message = "iOS could not remove some photos (\(code)). Try again, or one year at a time."
            }
            break
        }
        UIApplication.shared.isIdleTimerDisabled = false
        if result.removed == 0, result.message == nil {
            result.message = "The photos changed since the check, so all of them were kept. Check again to continue."
        }
        review = nil
        deletion = result
        activity = .idle
        await scanIfPossible()
    }

    func dismissDeletion() { deletion = nil }

    private func waitUntilActive() async {
        while UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(300)) }
    }
}
