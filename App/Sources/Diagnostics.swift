import BackupCore
import Foundation
import UIKit

/// A small local log for testing on a real phone. It never holds file names, places or dates taken,
/// and it only leaves the phone if the user shares it.
enum Diagnostics {
    private static let queue = DispatchQueue(label: "diagnostics")
    static let file = URL.applicationSupportDirectory.appendingPathComponent("diagnostics.txt")

    static func log(_ text: String) {
        let line = Date().formatted(.iso8601) + "  " + text + "\n"
        queue.async {
            let manager = FileManager.default
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = try? manager.attributesOfItem(atPath: file.path)[.size] as? Int, size > 1_000_000 {
                try? manager.removeItem(at: file)
            }
            if !manager.fileExists(atPath: file.path) { manager.createFile(atPath: file.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: file) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    static func text() async -> String {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: (try? String(contentsOf: file, encoding: .utf8)) ?? "") }
        }
    }

    static func clear() { queue.async { try? FileManager.default.removeItem(at: file) } }

    static func code(_ error: any Error) -> String {
        // Codes only: Apple's descriptions can contain file names. The app's own drive errors cannot.
        if let error = error as? VolumeError { return "\(error)" }
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    @MainActor static func deviceState() -> String {
        let state = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "?"
        }
        return "app=\(state) unlocked=\(UIApplication.shared.isProtectedDataAvailable) "
            + "heat=\(ProcessInfo.processInfo.thermalState.rawValue) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
    }

    /// Measures the drive with a temporary file that is removed afterwards.
    static func testDrive(_ volume: any BackupVolume, megabytes: Int = 256) async -> String {
        do {
            let partial = try volume.makePartial()
            defer { partial.discard() }
            let block = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
            let clock = ContinuousClock()
            let write = try clock.measure {
                for _ in 0..<megabytes { try partial.write(block) }
                try partial.finish(date: nil)
            }
            let read = try clock.measure { _ = try volume.digest(ofPartial: partial) { _ in } }
            let speed = { (time: Duration) in Int(Double(megabytes) / max(0.001, time / .seconds(1))) }
            return "write \(speed(write)) MB/s, read back \(speed(read)) MB/s, free \(try volume.freeBytes() ?? -1)"
        } catch {
            return "drive test failed: \(code(error))"
        }
    }
}

/// Lets the automated tests use a folder in the app instead of a real drive. Not in release builds.
enum TestSupport {
    #if DEBUG
    static var isActive: Bool { ProcessInfo.processInfo.arguments.contains("-test-drive") }
    #else
    static let isActive = false
    #endif

    static func makeDrive() throws -> URL {
        let url = URL.documentsDirectory.appendingPathComponent("Test Drive", isDirectory: true)
        if ProcessInfo.processInfo.arguments.contains("-test-reset") { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
