import Foundation

/// Small helpers for reading raw EDID bytes.
enum EDID {
    /// Manufacturer and product code as hex, for example "10acfda2" for the AW3926QW.
    /// Override files use this as their name: `<productKey>.bin`.
    static func productKey(_ edid: Data) -> String {
        Array(edid)[8..<12].map { String(format: "%02x", $0) }.joined()
    }

    /// The monitor name from the 0xFC descriptor in the base block.
    static func name(_ edid: Data) -> String? {
        let bytes = Array(edid)
        guard bytes.count >= 128 else { return nil }
        for offset in stride(from: 54, to: 126, by: 18)
        where bytes[offset] == 0 && bytes[offset + 1] == 0 && bytes[offset + 3] == 0xFC {
            let text = bytes[(offset + 5)..<(offset + 18)].prefix { $0 != 0x0A }
            return String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// Checks the fixed header and the checksum of every 128-byte block.
    static func validationError(_ edid: Data) -> String? {
        let bytes = Array(edid)
        guard bytes.count >= 128, bytes.count % 128 == 0 else { return "length \(bytes.count) is not a multiple of 128" }
        guard bytes[0..<8] == [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00] else { return "missing EDID header" }
        for block in 0..<(bytes.count / 128) {
            let sum = bytes[(block * 128)..<((block + 1) * 128)].reduce(0) { ($0 + Int($1)) & 0xFF }
            if sum != 0 { return "bad checksum in block \(block)" }
        }
        // More blocks than the header declares is valid: HDMI 2.1 monitors declare the real count
        // in an HF-EEODB block inside the CTA extension.
        let declaredExtensions = Int(bytes[126])
        guard bytes.count >= (declaredExtensions + 1) * 128 else {
            return "header says \(declaredExtensions) extension blocks, file has \(bytes.count / 128 - 1)"
        }
        return nil
    }
}
