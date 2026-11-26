import Foundation
import os

/// Applies `<productKey>.bin` files from the EDID folder to matching external displays.
final class EDIDOverrides {
    enum State {
        case noOverride
        case active
        case pending
        case invalid(String)
        case rateLimited

        var label: String {
            switch self {
            case .noOverride: return "no override file"
            case .active: return "override active"
            case .pending: return "override not applied"
            case .invalid(let reason): return "override file invalid: \(reason)"
            case .rateLimited: return "stopped retrying, see log"
            }
        }
    }

    struct Status {
        let name: String
        let productKey: String
        let state: State
        /// Fastest refresh rate in the EDID macOS uses now, rounded to whole Hz.
        let fastestRefresh: Int
    }

    let directory: URL
    private var recentApplies: [String: [Date]] = [:]
    private let log = Logger(subsystem: "local.edidit", category: "edid")

    init(directory: URL) {
        self.directory = directory
    }

    func fileURL(for productKey: String) -> URL {
        directory.appending(path: "\(productKey).bin")
    }

    /// The monitor's own EDID, saved the first time EDIDIt sees it without an override.
    func backupURL(for productKey: String) -> URL {
        directory.appending(path: "Backups/\(productKey).bin")
    }

    // MARK: - Backups and generated overrides

    /// Saves the EDID of every display that has no override active and no backup yet.
    func backUpOriginals() {
        for port in IOAV.externalPorts() {
            let url = backupURL(for: port.productKey)
            guard !FileManager.default.fileExists(atPath: url.path), !isActive(port) else { continue }
            try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! port.edid.write(to: url)
            log.info("Backed up the original EDID of \(port.name, privacy: .public)")
        }
    }

    /// Displays whose original EDID is unknown because an override is active and there is no backup.
    func portsMissingOriginal() -> [IOAV.Port] {
        IOAV.externalPorts().filter { isActive($0) && !FileManager.default.fileExists(atPath: backupURL(for: $0.productKey).path) }
    }

    /// Removes the overrides from the given displays only, so their original EDID can be read.
    func clear(_ ports: [IOAV.Port]) {
        for port in ports {
            log.info("Cleared EDID override on \(port.name, privacy: .public): \(IOAV.clearVirtualEDID(on: port))")
        }
    }

    struct Plan {
        let name: String
        let productKey: String
        let result: EDIDLimiter.Result
    }

    /// Works out a limited EDID for every display, from its backed-up original. Writes nothing.
    /// Call `backUpOriginals()` first.
    func planLimitedOverrides(maxRefresh: Int) -> [Plan] {
        IOAV.externalPorts().map { port in
            let original = try! Data(contentsOf: backupURL(for: port.productKey))
            return Plan(name: port.name, productKey: port.productKey, result: EDIDLimiter.limit(original, maxRefresh: maxRefresh))
        }
    }

    /// Writes the override files for every plan that changes something.
    /// A display with nothing to change loses any override it had.
    func write(_ plans: [Plan]) {
        for plan in plans {
            let url = fileURL(for: plan.productKey)
            if plan.result.changedAnything {
                try! plan.result.edid.write(to: url)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try! FileManager.default.removeItem(at: url)
            }
        }
        recentApplies.removeAll()
    }

    /// Clears every active override and moves the override files to Removed/<date>/.
    /// Backups stay where they are.
    func removeAllOverrides() {
        clear(IOAV.externalPorts().filter(isActive))
        let files = try! FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bin" }
        guard !files.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = directory.appending(path: "Removed/\(stamp)")
        try! FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for file in files {
            try! FileManager.default.moveItem(at: file, to: destination.appending(path: file.lastPathComponent))
        }
        recentApplies.removeAll()
    }

    private func isActive(_ port: IOAV.Port) -> Bool {
        if case .active = state(of: port) { return true }
        return false
    }

    /// Reports what each connected display uses now. Changes nothing.
    func statuses() -> [Status] {
        IOAV.externalPorts().map {
            Status(
                name: $0.name,
                productKey: $0.productKey,
                state: state(of: $0),
                fastestRefresh: Int(EDIDLimiter.fastestRefresh($0.edid).rounded())
            )
        }
    }

    /// Applies every override that is not active yet.
    /// Returns how many were applied. macOS reconnects each of those displays.
    @discardableResult
    func applyAll() -> Int {
        var applied = 0
        for port in IOAV.externalPorts() {
            guard case .pending = state(of: port) else { continue }
            let key = port.productKey

            // Guard against a loop if macOS keeps dropping the override.
            let now = Date()
            var history = (recentApplies[key] ?? []).filter { now.timeIntervalSince($0) < 120 }
            guard history.count < 3 else {
                log.error("Not applying \(key, privacy: .public) again: applied 3 times in 2 minutes")
                continue
            }
            history.append(now)
            recentApplies[key] = history

            let override = try! Data(contentsOf: fileURL(for: key))
            let result = IOAV.setVirtualEDID(override, on: port)
            if result == kIOReturnSuccess {
                log.info("Applied EDID override to \(port.name, privacy: .public) (\(key, privacy: .public))")
                applied += 1
            } else {
                log.error("Applying EDID override to \(key, privacy: .public) failed: \(result)")
            }
        }
        return applied
    }

    /// Removes every active override. macOS goes back to each monitor's own EDID.
    func clearAll() {
        for port in IOAV.externalPorts() {
            guard case .active = state(of: port) else { continue }
            let result = IOAV.clearVirtualEDID(on: port)
            log.info("Cleared EDID override on \(port.name, privacy: .public): \(result)")
        }
        recentApplies.removeAll()
    }

    private func state(of port: IOAV.Port) -> State {
        let key = port.productKey
        let url = fileURL(for: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return .noOverride }
        let override = try! Data(contentsOf: url)
        if let problem = EDID.validationError(override) { return .invalid(problem) }
        guard EDID.productKey(override) == key else { return .invalid("file is for \(EDID.productKey(override))") }
        if port.edid == override { return .active }
        if let history = recentApplies[key], history.filter({ Date().timeIntervalSince($0) < 120 }).count >= 3 {
            return .rateLimited
        }
        return .pending
    }
}
