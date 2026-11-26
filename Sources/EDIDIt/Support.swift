import Foundation

enum Support {
    /// ~/Library/Application Support/EDIDIt, with the EDID folder inside it.
    static let directory: URL = {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "EDIDIt")
        try! FileManager.default.createDirectory(at: directory.appending(path: "EDID"), withIntermediateDirectories: true)
        return directory
    }()
}
