import AppKit

// Command-line mode, for scripts and testing:
//   EDIDIt --status | --save-layout | --restore-layout | --limit <in> <out> <hz>
let arguments = CommandLine.arguments.dropFirst()
if let command = arguments.first, command.hasPrefix("--") {
    let overrides = EDIDOverrides(directory: Support.directory.appending(path: "EDID"))
    let profiles = ProfileStore(file: Support.directory.appending(path: "layouts.json"))
    let profile = DisplayLayout.currentProfileKey()

    switch command {
    case "--status":
        print("EDID API available: \(IOAV.isAvailable)")
        for status in overrides.statuses() {
            print("  \(status.name) (\(status.productKey)): \(status.state.label), \(status.fastestRefresh) Hz maximum")
        }
        print("Connected: \(profile)")
        for display in DisplayLayout.capture().displays {
            print("  \(display.name): \(display.width)x\(display.height) @ \(display.refreshRate)Hz, origin \(display.originX),\(display.originY), rotation \(display.rotation)\(display.isMain ? ", main" : "")")
        }
        if let current = profiles.profile(for: profile) {
            let layouts = current.layouts.map { $0.id == current.activeLayoutID ? "[\($0.name)]" : $0.name }
            print("Profile: \(current.name), layouts: \(layouts.joined(separator: ", "))")
            print("Active layout differs now: \(DisplayLayout.differs(from: current.activeLayout.layout))")
        } else {
            print("Profile: none saved for these displays")
        }
        print("All profiles: \(profiles.sorted.map { "\($0.profile.name) (\($0.profile.layouts.count))" }.joined(separator: "; "))")
    case "--limit":
        // --limit <input.bin> <output.bin> <max Hz>: writes a limited copy. Touches no display.
        let input = arguments.dropFirst().first!
        let output = arguments.dropFirst(2).first!
        let result = EDIDLimiter.limit(try! Data(contentsOf: URL(fileURLWithPath: input)), maxRefresh: Int(arguments.dropFirst(3).first!)!)
        result.removed.forEach { print("removed  \($0)") }
        result.adjusted.forEach { print("adjusted \($0)") }
        print("valid: \(EDID.validationError(result.edid) ?? "yes")")
        try! result.edid.write(to: URL(fileURLWithPath: output))
    case "--save-layout":
        // Overwrites the active layout of the connected displays.
        profiles.saveActive(DisplayLayout.capture(), for: profile)
        print("Saved \"\(profiles.profile(for: profile)!.activeLayout.name)\" in \(profiles.profile(for: profile)!.name)")
    case "--restore-layout":
        print("Changed: \(DisplayLayout.restore(profiles.profile(for: profile)!.activeLayout.layout))")
    default:
        print("Unknown option \(command). Use --status, --save-layout or --restore-layout.")
        exit(2)
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
