import AppKit
import CoreGraphics
import os

/// The saved settings for one display.
struct DisplayState: Codable, Equatable {
    let key: String
    let name: String
    let originX: Int
    let originY: Int
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let rotation: Int
    let isMain: Bool
}

/// The saved settings for one set of connected displays.
struct Layout: Codable {
    let displays: [DisplayState]
    let savedAt: Date
}

/// Reads the current display arrangement and puts a saved one back.
enum DisplayLayout {
    private static let log = Logger(subsystem: "local.edidit", category: "layout")

    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Identifies a monitor across reconnects. The display ID macOS hands out can change.
    static func key(of id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }

    /// Identifies a set of connected displays, for example "clamshell with three monitors".
    static func currentProfileKey() -> String {
        activeDisplays().map(key(of:)).sorted().joined(separator: "+")
    }

    static func capture() -> Layout {
        Layout(displays: activeDisplays().map(state(of:)), savedAt: Date())
    }

    /// Moves the connected displays toward the saved layout.
    /// Returns true when it changed something. macOS then reports a display change,
    /// and the next pass continues until nothing differs.
    @discardableResult
    static func restore(_ layout: Layout) -> Bool {
        let connected = Dictionary(activeDisplays().map { (key(of: $0), $0) }, uniquingKeysWith: { first, _ in first })
        let targets = layout.displays.compactMap { saved in connected[saved.key].map { (saved, $0) } }

        // Rotation changes the bounds of a display, so do it first and let the next pass do the rest.
        var rotated = false
        for (saved, id) in targets where Int(CGDisplayRotation(id)) != saved.rotation {
            log.info("Rotating \(saved.name, privacy: .public) to \(saved.rotation)°")
            rotated = Rotation.set(id, degrees: saved.rotation) || rotated
        }
        if rotated { return true }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        var changed = false
        for (saved, id) in targets {
            let current = CGDisplayCopyDisplayMode(id)!
            if !matches(current, saved) {
                if let mode = modes(of: id).first(where: { matches($0, saved) }) {
                    log.info("Setting mode on \(saved.name, privacy: .public)")
                    CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
                    changed = true
                } else {
                    log.error("Saved mode for \(saved.name, privacy: .public) is not available now")
                }
            }
            let origin = CGDisplayBounds(id).origin
            if Int(origin.x) != saved.originX || Int(origin.y) != saved.originY {
                log.info("Moving \(saved.name, privacy: .public) to \(saved.originX),\(saved.originY)")
                CGConfigureDisplayOrigin(config, id, Int32(saved.originX), Int32(saved.originY))
                changed = true
            }
        }
        if changed {
            CGCompleteDisplayConfiguration(config, .permanently)
        } else {
            CGCancelDisplayConfiguration(config)
        }
        return changed
    }

    static func differs(from layout: Layout) -> Bool {
        let current = Dictionary(capture().displays.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return layout.displays.contains { saved in current[saved.key].map { $0 != saved } ?? false }
    }

    private static func state(of id: CGDirectDisplayID) -> DisplayState {
        let mode = CGDisplayCopyDisplayMode(id)!
        let bounds = CGDisplayBounds(id)
        return DisplayState(
            key: key(of: id),
            name: name(of: id),
            originX: Int(bounds.origin.x),
            originY: Int(bounds.origin.y),
            width: mode.width,
            height: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            refreshRate: mode.refreshRate,
            rotation: Int(CGDisplayRotation(id)),
            isMain: CGDisplayIsMain(id) != 0
        )
    }

    private static func name(of id: CGDirectDisplayID) -> String {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value == id
        }
        return screen?.localizedName ?? "Display \(id)"
    }

    private static func modes(of id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return CGDisplayCopyAllDisplayModes(id, options) as! [CGDisplayMode]
    }

    private static func matches(_ mode: CGDisplayMode, _ saved: DisplayState) -> Bool {
        mode.width == saved.width && mode.height == saved.height
            && mode.pixelWidth == saved.pixelWidth && mode.pixelHeight == saved.pixelHeight
            && abs(mode.refreshRate - saved.refreshRate) < 0.5
    }
}

/// Sets display rotation through the private MonitorPanel framework
/// (the same one System Settings uses). There is no public API for this.
enum Rotation {
    private typealias SetOrientation = @convention(c) (NSObject, Selector, Int32) -> Void

    static func set(_ id: CGDirectDisplayID, degrees: Int) -> Bool {
        guard dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_NOW) != nil,
              let managerClass = NSClassFromString("MPDisplayMgr") as? NSObject.Type
        else { return false }
        let manager = managerClass.init()
        let displays = manager.value(forKey: "displays") as! [NSObject]
        guard let display = displays.first(where: { ($0.value(forKey: "displayID") as! NSNumber).uint32Value == id })
        else { return false }
        let selector = NSSelectorFromString("setOrientation:")
        guard display.responds(to: selector) else { return false }
        unsafeBitCast(display.method(for: selector), to: SetOrientation.self)(display, selector, Int32(degrees))
        return true
    }
}
