import AppKit
import ServiceManagement
import os

/// C callback for display changes. It must not capture context, so it gets the delegate from userInfo.
private let displayReconfigured: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
    guard !flags.contains(.beginConfigurationFlag) else { return }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(userInfo!).takeUnretainedValue()
    DispatchQueue.main.async { delegate.scheduleSync() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Setting {
        static let applyOverrides = "applyOverrides"
        static let autoRestore = "autoRestore"
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let overrides: EDIDOverrides
    private let profiles: ProfileStore
    private let defaults = UserDefaults.standard
    private let log = Logger(subsystem: "local.edidit", category: "app")
    private var pendingSync: DispatchWorkItem?
    private var recentRestores: [Date] = []
    private var lastProfile: String?
    /// Auto-restore runs only in this window after launch, wake or a change in which displays
    /// are connected. Changes you make in System Settings at other times stay as they are.
    private var restoreArmedUntil = Date.distantPast

    override init() {
        overrides = EDIDOverrides(directory: Support.directory.appending(path: "EDID"))
        profiles = ProfileStore(file: Support.directory.appending(path: "layouts.json"))
        defaults.register(defaults: [Setting.applyOverrides: true, Setting.autoRestore: true])
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button!.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "EDIDIt")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        CGDisplayRegisterReconfigurationCallback(displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.armRestore()
            self?.scheduleSync()
        }

        armRestore()
        scheduleSync(after: 1)
    }

    private func armRestore() {
        restoreArmedUntil = Date().addingTimeInterval(30)
    }

    // MARK: - Sync

    /// macOS sends many change events while displays connect. Wait until they settle.
    func scheduleSync(after delay: TimeInterval = 2.5) {
        pendingSync?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.sync() }
        pendingSync = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func sync() {
        let profile = DisplayLayout.currentProfileKey()
        if profile != lastProfile {
            lastProfile = profile
            armRestore()
        }

        if IOAV.isAvailable { overrides.backUpOriginals() }

        if defaults.bool(forKey: Setting.applyOverrides), IOAV.isAvailable {
            // Applying reconnects the display. Restore the layout on the next pass.
            if overrides.applyAll() > 0 {
                armRestore()
                return
            }
        }

        guard defaults.bool(forKey: Setting.autoRestore),
              Date() < restoreArmedUntil,
              let saved = profiles.profile(for: profile)?.activeLayout.layout,
              DisplayLayout.differs(from: saved)
        else { return }

        let now = Date()
        recentRestores = recentRestores.filter { now.timeIntervalSince($0) < 60 }
        guard recentRestores.count < 5 else {
            log.error("Layout restore ran 5 times in 1 minute without settling. Stopped until the next display change.")
            return
        }
        if DisplayLayout.restore(saved) { recentRestores.append(now) }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(.sectionHeader(title: "EDID overrides"))
        if IOAV.isAvailable {
            menu.addItem(toggle("Apply EDID overrides", Setting.applyOverrides, #selector(toggleOverrides)))
            let statuses = overrides.statuses()
            if statuses.isEmpty { menu.addItem(info("No external displays")) }
            // Displays with an active override first, then by name.
            let isActive = { (status: EDIDOverrides.Status) -> Bool in
                if case .active = status.state { return true }
                return false
            }
            statuses
                .sorted { (isActive($0) ? 0 : 1, $0.name.lowercased()) < (isActive($1) ? 0 : 1, $1.name.lowercased()) }
                .forEach { menu.addItem(statusLine($0)) }

            let limitItem = NSMenuItem(title: "Limit refresh rate on all displays", action: nil, keyEquivalent: "")
            let limitMenu = NSMenu()
            for hz in [144, 120, 60] {
                let item = action("\(hz) Hz maximum…", #selector(createLimitedOverrides(_:)))
                item.tag = hz
                limitMenu.addItem(item)
            }
            limitMenu.addItem(.separator())
            limitMenu.addItem(action("Remove all overrides…", #selector(removeAllOverrides)))
            limitItem.submenu = limitMenu
            menu.addItem(limitItem)
        } else {
            menu.addItem(info("The EDID API is not available on this macOS version"))
        }
        menu.addItem(action("Open EDID folder…", #selector(openEDIDFolder)))

        menu.addItem(.separator())
        addLayoutSection(to: menu)

        menu.addItem(.separator())
        let login = action("Launch at login", #selector(toggleLaunchAtLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(action("Quit EDIDIt", #selector(quit)))
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    private func toggle(_ title: String, _ setting: String, _ selector: Selector) -> NSMenuItem {
        let item = action(title, selector)
        item.state = defaults.bool(forKey: setting) ? .on : .off
        return item
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// One display and its override state, with a coloured icon. Information only, so disabled.
    private func statusLine(_ status: EDIDOverrides.Status) -> NSMenuItem {
        // Above 144 Hz, an M5 Pro reserves 2 display pipes for one monitor (Apple's three-display limit).
        let needsOverride = status.fastestRefresh > 144
        let (symbol, color, text): (String, NSColor, String) = switch status.state {
        case .active: ("checkmark.circle.fill", .systemGreen, "\(status.fastestRefresh) Hz maximum")
        case .noOverride where needsOverride: ("exclamationmark.circle.fill", .systemOrange, "No override")
        case .noOverride: ("minus.circle", .secondaryLabelColor, "No override required")
        case .pending: ("exclamationmark.circle.fill", .systemOrange, "Override not applied")
        case .invalid, .rateLimited: ("xmark.octagon.fill", .systemRed, status.state.label)
        }
        let item = info("\(status.name): \(text)")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(paletteColors: [color]))
        item.indentationLevel = 1
        item.toolTip = "Override file: \(status.productKey).bin"
        return item
    }

    // MARK: - Actions

    /// Turning this on applies the overrides at once and resets the retry limit.
    @objc private func toggleOverrides() {
        let enabled = !defaults.bool(forKey: Setting.applyOverrides)
        defaults.set(enabled, forKey: Setting.applyOverrides)
        if enabled { scheduleSync(after: 0) } else { overrides.clearAll() }
    }

    @objc private func createLimitedOverrides(_ sender: NSMenuItem) {
        createLimitedOverrides(maxRefresh: sender.tag)
    }

    private func createLimitedOverrides(maxRefresh: Int) {
        NSApp.activate()
        // The limit is worked out from each monitor's own EDID. If an override hides it
        // and there is no backup, turn that override off and read the EDID again.
        let missing = overrides.portsMissingOriginal()
        if !missing.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Read the original EDID first?"
            alert.informativeText = """
                An override is active on \(missing.map(\.name).joined(separator: ", ")), and there is no backup of the \
                monitor's own EDID. EDIDIt will turn the override off for a moment to read it. \
                The screen flickers and can go dark for a few seconds.
                """
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            overrides.clear(missing)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                self?.createLimitedOverrides(maxRefresh: maxRefresh)
            }
            return
        }

        overrides.backUpOriginals()
        let plans = overrides.planLimitedOverrides(maxRefresh: maxRefresh)
        let summary = plans.map { plan in
            guard plan.result.changedAnything else { return "\(plan.name): nothing above \(maxRefresh) Hz" }
            let lines = plan.result.removed.map { "  – remove \($0)" } + plan.result.adjusted.map { "  – \($0)" }
            return "\(plan.name):\n" + lines.joined(separator: "\n")
        }.joined(separator: "\n\n")

        let alert = NSAlert()
        alert.messageText = "Limit all displays to \(maxRefresh) Hz?"
        alert.informativeText = """
            \(summary.isEmpty ? "No external displays found." : summary)

            The original EDIDs are backed up in the EDID folder. Use "Remove all overrides" to go back. \
            Nothing is written to the monitors.
            """
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        guard !plans.isEmpty, alert.runModal() == .alertFirstButtonReturn else { return }

        overrides.write(plans)
        defaults.set(true, forKey: Setting.applyOverrides)
        // Displays that now have no override file still show their previous override. Clear those.
        overrides.clear(IOAV.externalPorts().filter { port in
            plans.contains { $0.productKey == port.productKey && !$0.result.changedAnything }
                && port.edid != (try! Data(contentsOf: overrides.backupURL(for: port.productKey)))
        })
        scheduleSync(after: 0)
    }

    @objc private func removeAllOverrides() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Remove all EDID overrides?"
        alert.informativeText = """
            Every display goes back to its own EDID. A monitor with a refresh rate above what your Mac can \
            drive on three displays can take a second display pipe again, and one screen can go dark.

            The override files move to EDID/Removed. The backups stay.
            """
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        overrides.removeAllOverrides()
    }

    @objc private func openEDIDFolder() {
        NSWorkspace.shared.open(overrides.directory)
    }

    // MARK: - Profiles and layouts

    /// Identifies a profile, and optionally one of its layouts, from a menu item.
    private struct LayoutRef {
        let profileKey: String
        let layoutID: UUID?
    }

    private func addLayoutSection(to menu: NSMenu) {
        let currentKey = DisplayLayout.currentProfileKey()
        let current = profiles.profile(for: currentKey)

        menu.addItem(.sectionHeader(title: current.map { "Layout: \($0.name)" } ?? "Layout"))
        if let current {
            // One click switches to a layout and applies it.
            for saved in current.layouts {
                let item = action(saved.name, #selector(selectLayout(_:)))
                item.state = saved.id == current.activeLayoutID ? .on : .off
                item.representedObject = LayoutRef(profileKey: currentKey, layoutID: saved.id)
                item.toolTip = "Saved \(saved.layout.savedAt.formatted(date: .abbreviated, time: .shortened))"
                menu.addItem(item)
            }
            menu.addItem(.separator())
            menu.addItem(action("Save current layout as \"\(current.activeLayout.name)\"", #selector(saveLayout)))
        } else {
            menu.addItem(info("No saved layout for these displays"))
            menu.addItem(action("Save current layout", #selector(saveLayout)))
        }
        menu.addItem(action("Save as new layout…", #selector(saveLayoutAs)))
        menu.addItem(toggle("Restore layout automatically", Setting.autoRestore, #selector(toggleAutoRestore)))

        let profilesItem = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        let profilesMenu = NSMenu()
        if profiles.sorted.isEmpty { profilesMenu.addItem(info("No profiles saved")) }
        for (key, profile) in profiles.sorted {
            let item = NSMenuItem(title: profile.name, action: nil, keyEquivalent: "")
            item.state = key == currentKey ? .on : .off
            item.toolTip = key == currentKey ? "These monitors are connected now" : nil
            item.submenu = manageMenu(for: key, profile)
            profilesMenu.addItem(item)
        }
        profilesItem.submenu = profilesMenu
        menu.addItem(profilesItem)
    }

    private func manageMenu(for key: String, _ profile: Profile) -> NSMenu {
        let menu = NSMenu()
        let rename = action("Rename profile…", #selector(renameProfile(_:)))
        rename.representedObject = LayoutRef(profileKey: key, layoutID: nil)
        menu.addItem(rename)
        let delete = action("Delete profile…", #selector(deleteProfile(_:)))
        delete.representedObject = LayoutRef(profileKey: key, layoutID: nil)
        menu.addItem(delete)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Layouts"))
        for saved in profile.layouts {
            let ref = LayoutRef(profileKey: key, layoutID: saved.id)
            let layoutItem = NSMenuItem(title: saved.name, action: nil, keyEquivalent: "")
            layoutItem.state = saved.id == profile.activeLayoutID ? .on : .off
            let layoutMenu = NSMenu()
            let renameLayout = action("Rename…", #selector(renameLayout(_:)))
            renameLayout.representedObject = ref
            layoutMenu.addItem(renameLayout)
            let deleteLayout = action("Delete…", #selector(deleteLayout(_:)))
            deleteLayout.representedObject = ref
            layoutMenu.addItem(deleteLayout)
            layoutItem.submenu = layoutMenu
            menu.addItem(layoutItem)
        }
        return menu
    }

    @objc private func selectLayout(_ sender: NSMenuItem) {
        let ref = sender.representedObject as! LayoutRef
        profiles.setActiveLayout(ref.layoutID!, for: ref.profileKey)
        recentRestores.removeAll()
        DisplayLayout.restore(profiles.profile(for: ref.profileKey)!.activeLayout.layout)
    }

    /// Overwrites the active layout of the connected monitors, or creates their profile.
    @objc private func saveLayout() {
        profiles.saveActive(DisplayLayout.capture(), for: DisplayLayout.currentProfileKey())
    }

    @objc private func saveLayoutAs() {
        let key = DisplayLayout.currentProfileKey()
        let suggestion = "Layout \((profiles.profile(for: key)?.layouts.count ?? 0) + 1)"
        guard let name = askForName("Save the current layout as", initial: suggestion) else { return }
        profiles.addLayout(named: name, DisplayLayout.capture(), for: key)
    }

    @objc private func renameProfile(_ sender: NSMenuItem) {
        let ref = sender.representedObject as! LayoutRef
        guard let name = askForName("Rename profile", initial: profiles.profile(for: ref.profileKey)!.name) else { return }
        profiles.renameProfile(ref.profileKey, to: name)
    }

    @objc private func deleteProfile(_ sender: NSMenuItem) {
        let ref = sender.representedObject as! LayoutRef
        let profile = profiles.profile(for: ref.profileKey)!
        guard confirm(
            "Delete the profile \"\(profile.name)\"?",
            "Its \(profile.layouts.count) saved layout(s) are deleted. Your displays do not change.",
            button: "Delete"
        ) else { return }
        profiles.deleteProfile(ref.profileKey)
    }

    @objc private func renameLayout(_ sender: NSMenuItem) {
        let ref = sender.representedObject as! LayoutRef
        let current = profiles.profile(for: ref.profileKey)!.layouts.first { $0.id == ref.layoutID! }!
        guard let name = askForName("Rename layout", initial: current.name) else { return }
        profiles.renameLayout(ref.layoutID!, in: ref.profileKey, to: name)
    }

    @objc private func deleteLayout(_ sender: NSMenuItem) {
        let ref = sender.representedObject as! LayoutRef
        let profile = profiles.profile(for: ref.profileKey)!
        let layout = profile.layouts.first { $0.id == ref.layoutID! }!
        let note = profile.layouts.count == 1
            ? "It is the only layout in \"\(profile.name)\", so the profile is deleted too."
            : "Your displays do not change."
        guard confirm("Delete the layout \"\(layout.name)\"?", note, button: "Delete") else { return }
        profiles.deleteLayout(ref.layoutID!, in: ref.profileKey)
    }

    private func askForName(_ title: String, initial: String) -> String? {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func confirm(_ title: String, _ text: String, button: String) -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func toggleAutoRestore() {
        defaults.set(!defaults.bool(forKey: Setting.autoRestore), forKey: Setting.autoRestore)
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
