import Foundation

enum Support {
    /// ~/Library/Application Support/EDIDIt, with the EDID folder inside it.
    /// Earlier versions were called DisplayKeeper. Their folder moves here on first use.
    static let directory: URL = {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appending(path: "EDIDIt")
        let oldDirectory = base.appending(path: "DisplayKeeper")
        if !fileManager.fileExists(atPath: directory.path), fileManager.fileExists(atPath: oldDirectory.path) {
            try! fileManager.moveItem(at: oldDirectory, to: directory)
        }
        try! fileManager.createDirectory(at: directory.appending(path: "EDID"), withIntermediateDirectories: true)
        return directory
    }()
}
