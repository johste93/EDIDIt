import Foundation

/// A named layout, for example "Coding" or "Gaming".
struct SavedLayout: Codable {
    let id: UUID
    var name: String
    var layout: Layout
}

/// One combination of connected monitors, with its saved layouts.
/// Auto-restore uses the active layout.
struct Profile: Codable {
    var name: String
    var layouts: [SavedLayout]
    var activeLayoutID: UUID

    var activeLayout: SavedLayout { layouts.first { $0.id == activeLayoutID }! }
}

/// Saves profiles as JSON. The key of a profile is `DisplayLayout.currentProfileKey()`
/// for its monitors.
final class ProfileStore {
    private struct StoreFile: Codable {
        var version = 2
        var profiles: [String: Profile]
    }

    private let file: URL
    private(set) var profiles: [String: Profile]

    init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else {
            profiles = [:]
            return
        }
        let data = try! Data(contentsOf: file)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        struct VersionProbe: Decodable { let version: Int? }
        if try! decoder.decode(VersionProbe.self, from: data).version == 2 {
            profiles = try! decoder.decode(StoreFile.self, from: data).profiles
        } else {
            // Version 1 kept one layout per monitor combination. Each becomes a profile
            // with one layout called "Default".
            let old = try! decoder.decode([String: Layout].self, from: data)
            profiles = old.mapValues { layout in
                let saved = SavedLayout(id: UUID(), name: "Default", layout: layout)
                return Profile(name: Self.defaultName(for: layout), layouts: [saved], activeLayoutID: saved.id)
            }
            write()
        }
    }

    /// Profiles sorted by name, with their keys.
    var sorted: [(key: String, profile: Profile)] {
        profiles.map { ($0.key, $0.value) }.sorted { $0.profile.name.lowercased() < $1.profile.name.lowercased() }
    }

    func profile(for key: String) -> Profile? { profiles[key] }

    /// Overwrites the active layout of the profile, or creates the profile with a "Default" layout.
    func saveActive(_ layout: Layout, for key: String) {
        guard var profile = profiles[key] else {
            addLayout(named: "Default", layout, for: key)
            return
        }
        let index = profile.layouts.firstIndex { $0.id == profile.activeLayoutID }!
        profile.layouts[index].layout = layout
        profiles[key] = profile
        write()
    }

    /// Adds a layout and makes it the active one. Creates the profile when needed.
    func addLayout(named name: String, _ layout: Layout, for key: String) {
        let saved = SavedLayout(id: UUID(), name: name, layout: layout)
        if var profile = profiles[key] {
            profile.layouts.append(saved)
            profile.activeLayoutID = saved.id
            profiles[key] = profile
        } else {
            profiles[key] = Profile(name: Self.defaultName(for: layout), layouts: [saved], activeLayoutID: saved.id)
        }
        write()
    }

    func setActiveLayout(_ id: UUID, for key: String) {
        profiles[key]!.activeLayoutID = id
        write()
    }

    func renameProfile(_ key: String, to name: String) {
        profiles[key]!.name = name
        write()
    }

    func deleteProfile(_ key: String) {
        profiles[key] = nil
        write()
    }

    func renameLayout(_ id: UUID, in key: String, to name: String) {
        let index = profiles[key]!.layouts.firstIndex { $0.id == id }!
        profiles[key]!.layouts[index].name = name
        write()
    }

    /// Deleting the last layout deletes the profile. Deleting the active one activates the first left.
    func deleteLayout(_ id: UUID, in key: String) {
        var profile = profiles[key]!
        profile.layouts.removeAll { $0.id == id }
        if profile.layouts.isEmpty {
            profiles[key] = nil
        } else {
            if profile.activeLayoutID == id { profile.activeLayoutID = profile.layouts[0].id }
            profiles[key] = profile
        }
        write()
    }

    /// For example "AW2725QF + AW3926QW + Dell AW3821DW".
    static func defaultName(for layout: Layout) -> String {
        layout.displays.map(\.name).sorted().joined(separator: " + ")
    }

    private func write() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try! encoder.encode(StoreFile(profiles: profiles)).write(to: file, options: .atomic)
    }
}
