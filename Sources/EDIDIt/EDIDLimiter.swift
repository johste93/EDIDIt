import Foundation

/// Makes a copy of an EDID that offers no refresh rate above a limit.
///
/// macOS reserves display pipes for the fastest mode a monitor offers, not the mode in use.
/// Removing the fast modes lets one pipe drive the monitor.
///
/// What it changes:
/// - Base block: detailed timings, standard timings, and the range limits descriptor.
/// - CTA-861 block: detailed timings, the AMD FreeSync range, and the HDMI Forum VRR maximum.
/// - DisplayID block: Type I and Type VII detailed timings, and the range limits blocks.
/// It does not touch CTA video codes (VICs). Above 144 Hz they only describe small SD modes.
enum EDIDLimiter {
    struct Result {
        let edid: Data
        /// Modes taken out, for example "5120x2160 @ 165 Hz (DisplayID)".
        let removed: [String]
        /// Other fields changed, for example "FreeSync maximum 165 → 144 Hz".
        let adjusted: [String]

        var changedAnything: Bool { !removed.isEmpty || !adjusted.isEmpty }
    }

    private struct Timing {
        let width: Int
        let height: Int
        let refresh: Double
        let pixelClock: Double

        var label: String { "\(width)x\(height) @ \(Int(refresh.rounded())) Hz" }
    }

    static func limit(_ edid: Data, maxRefresh: Int) -> Result {
        var bytes = Array(edid)
        var removed: [String] = []
        var adjusted: [String] = []
        var fastestKeptClock = 0.0
        let limit = Double(maxRefresh) + 0.5

        let keep = { (timing: Timing, source: String) -> Bool in
            if timing.refresh > limit {
                removed.append("\(timing.label) (\(source))")
                return false
            }
            fastestKeptClock = max(fastestKeptClock, timing.pixelClock)
            return true
        }

        // Base block: detailed timings. A removed one becomes a dummy descriptor (tag 0x10).
        for offset in stride(from: 54, to: 126, by: 18) {
            guard let timing = detailedTiming(bytes, at: offset) else { continue }
            if !keep(timing, "base block") {
                bytes.replaceSubrange(offset..<(offset + 18), with: [0, 0, 0, 0x10] + [UInt8](repeating: 0, count: 14))
            }
        }

        // Base block: standard timings. 0x01 0x01 marks an unused slot.
        for offset in stride(from: 38, to: 54, by: 2) where !(bytes[offset] == 1 && bytes[offset + 1] == 1) && bytes[offset] != 0 {
            let refresh = Int(bytes[offset + 1] & 0x3F) + 60
            if Double(refresh) > limit {
                let width = (Int(bytes[offset]) + 31) * 8
                removed.append("\(width) wide @ \(refresh) Hz (standard timing)")
                bytes[offset] = 1
                bytes[offset + 1] = 1
            }
        }

        // Extension blocks.
        for block in 1..<(bytes.count / 128) {
            let start = block * 128
            switch bytes[start] {
            case 0x02: limitCTA(&bytes, start: start, maxRefresh: maxRefresh, keep: keep, adjusted: &adjusted)
            case 0x70: limitDisplayID(&bytes, start: start, maxRefresh: maxRefresh, keep: keep, adjusted: &adjusted)
            default: break
            }
        }

        // Base block: range limits descriptor. Done last, when the fastest kept clock is known.
        for offset in stride(from: 54, to: 126, by: 18)
        where bytes[offset] == 0 && bytes[offset + 1] == 0 && bytes[offset + 3] == 0xFD {
            let flags = bytes[offset + 4]
            let maxVertical = Int(bytes[offset + 6]) + (flags & 0x02 != 0 ? 255 : 0)
            if maxVertical > maxRefresh {
                bytes[offset + 6] = UInt8(maxRefresh)
                bytes[offset + 4] = flags & ~0x02
                adjusted.append("Range limits maximum \(maxVertical) → \(maxRefresh) Hz")
            }
            // Lower the pixel clock limit only when modes were removed. Otherwise there is nothing to fix.
            let neededClock = Int((fastestKeptClock / 10_000_000).rounded(.up))
            if !removed.isEmpty, fastestKeptClock > 0, neededClock < Int(bytes[offset + 9]) {
                adjusted.append("Range limits pixel clock \(Int(bytes[offset + 9]) * 10) → \(neededClock * 10) MHz")
                bytes[offset + 9] = UInt8(neededClock)
            }
        }

        fixChecksums(&bytes)
        return Result(edid: Data(bytes), removed: removed, adjusted: adjusted)
    }

    // MARK: - CTA-861

    private static func limitCTA(
        _ bytes: inout [UInt8], start: Int, maxRefresh: Int,
        keep: (Timing, String) -> Bool, adjusted: inout [String]
    ) {
        let dtdStart = Int(bytes[start + 2])
        guard dtdStart >= 4 else { return }

        var index = start + 4
        while index < start + dtdStart {
            let tag = bytes[index] >> 5
            let length = Int(bytes[index] & 0x1F)
            let payload = index + 1
            if tag == 3, length >= 3 {
                let oui = Array(bytes[payload..<(payload + 3)])
                if oui == [0x1A, 0x00, 0x00], length >= 7 {
                    // AMD FreeSync: byte 5 is the minimum, byte 6 the maximum refresh rate.
                    let oldMax = Int(bytes[payload + 6])
                    if oldMax > maxRefresh {
                        bytes[payload + 6] = UInt8(maxRefresh)
                        adjusted.append("FreeSync maximum \(oldMax) → \(maxRefresh) Hz")
                        // Later versions repeat the maximum as a 16-bit value at bytes 13–14.
                        if length >= 15, Int(bytes[payload + 13]) | Int(bytes[payload + 14]) << 8 == oldMax {
                            bytes[payload + 13] = UInt8(maxRefresh)
                            bytes[payload + 14] = 0
                        }
                    }
                } else if oui == [0xD8, 0x5D, 0xC4], length >= 10 {
                    // HDMI Forum: VRRmax is 10 bits, the top 2 in byte 8 and the low 8 in byte 9.
                    let vrrMax = Int(bytes[payload + 8] & 0xC0) << 2 | Int(bytes[payload + 9])
                    if vrrMax > maxRefresh {
                        bytes[payload + 8] = (bytes[payload + 8] & 0x3F) | UInt8((maxRefresh >> 8) & 0x03) << 6
                        bytes[payload + 9] = UInt8(maxRefresh & 0xFF)
                        adjusted.append("HDMI VRR maximum \(vrrMax) → \(maxRefresh) Hz")
                    }
                }
            }
            index = payload + length
        }

        // Detailed timings after the data blocks. Kept ones move up, the rest is zero-filled.
        var kept: [[UInt8]] = []
        var offset = start + dtdStart
        while offset + 18 <= start + 127, let timing = detailedTiming(bytes, at: offset) {
            if keep(timing, "CTA block") { kept.append(Array(bytes[offset..<(offset + 18)])) }
            offset += 18
        }
        let rewritten = kept.flatMap { $0 }
        let areaEnd = start + 127
        bytes.replaceSubrange(
            (start + dtdStart)..<areaEnd,
            with: rewritten + [UInt8](repeating: 0, count: areaEnd - start - dtdStart - rewritten.count)
        )
    }

    // MARK: - DisplayID

    private static func limitDisplayID(
        _ bytes: inout [UInt8], start: Int, maxRefresh: Int,
        keep: (Timing, String) -> Bool, adjusted: inout [String]
    ) {
        let sectionLength = Int(bytes[start + 2])
        let dataStart = start + 5
        var newData: [UInt8] = []
        var index = dataStart
        while index + 3 <= dataStart + sectionLength {
            let tag = bytes[index]
            let revision = bytes[index + 1]
            let length = Int(bytes[index + 2])
            if tag == 0 && length == 0 {
                // Padding to the end of the section. Keep it as it is.
                newData += bytes[index..<(dataStart + sectionLength)]
                break
            }
            var payload = Array(bytes[(index + 3)..<(index + 3 + length)])

            switch tag {
            case 0x03, 0x22:
                // Type I (10 kHz clock units) and Type VII (1 kHz units): 20 bytes per timing.
                let unit = tag == 0x03 ? 10_000.0 : 1_000.0
                var kept: [UInt8] = []
                for t in stride(from: 0, to: length - 19, by: 20) {
                    let entry = Array(payload[t..<(t + 20)])
                    if keep(displayIDTiming(entry, clockUnit: unit), "DisplayID") { kept += entry }
                }
                payload = kept
            case 0x09 where length >= 12:
                // DisplayID 1.x video timing range limits: byte 11 is the maximum refresh rate.
                if Int(payload[11]) > maxRefresh {
                    adjusted.append("DisplayID range maximum \(payload[11]) → \(maxRefresh) Hz")
                    payload[11] = UInt8(maxRefresh)
                }
            case 0x25 where length >= 8:
                // DisplayID 2.x dynamic video timing range: byte 7 is the maximum refresh rate.
                if Int(payload[7]) > maxRefresh {
                    adjusted.append("DisplayID range maximum \(payload[7]) → \(maxRefresh) Hz")
                    payload[7] = UInt8(maxRefresh)
                }
            default:
                break
            }
            if !(payload.isEmpty && (tag == 0x03 || tag == 0x22)) {
                newData += [tag, revision, UInt8(payload.count)] + payload
            }
            index += 3 + length
        }

        // Header: version, length, product type, extension count. Then data, then the section checksum.
        var section = [bytes[start + 1], UInt8(newData.count), bytes[start + 3], bytes[start + 4]] + newData
        section.append(UInt8((256 - section.reduce(0) { ($0 + Int($1)) & 0xFF }) & 0xFF))
        bytes.replaceSubrange(
            (start + 1)..<(start + 127),
            with: section + [UInt8](repeating: 0, count: 126 - section.count)
        )
    }

    /// The fastest refresh rate among the detailed timings this EDID offers.
    /// Reads the same places `limit` changes.
    static func fastestRefresh(_ edid: Data) -> Double {
        let bytes = Array(edid)
        var timings = stride(from: 54, to: 126, by: 18).compactMap { detailedTiming(bytes, at: $0) }
        for block in 1..<(bytes.count / 128) {
            let start = block * 128
            if bytes[start] == 0x02, bytes[start + 2] >= 4 {
                var offset = start + Int(bytes[start + 2])
                while offset + 18 <= start + 127, let timing = detailedTiming(bytes, at: offset) {
                    timings.append(timing)
                    offset += 18
                }
            } else if bytes[start] == 0x70 {
                let dataEnd = start + 5 + Int(bytes[start + 2])
                var index = start + 5
                while index + 3 <= dataEnd {
                    let tag = bytes[index]
                    let length = Int(bytes[index + 2])
                    if tag == 0 && length == 0 { break }
                    if tag == 0x03 || tag == 0x22 {
                        let unit = tag == 0x03 ? 10_000.0 : 1_000.0
                        for t in stride(from: index + 3, to: index + 3 + length - 19, by: 20) {
                            timings.append(displayIDTiming(Array(bytes[t..<(t + 20)]), clockUnit: unit))
                        }
                    }
                    index += 3 + length
                }
            }
        }
        return timings.map(\.refresh).max() ?? 0
    }

    // MARK: - Helpers

    private static func detailedTiming(_ bytes: [UInt8], at offset: Int) -> Timing? {
        let clock = Double(Int(bytes[offset]) | Int(bytes[offset + 1]) << 8) * 10_000
        guard clock > 0 else { return nil }
        let width = Int(bytes[offset + 2]) | Int(bytes[offset + 4] & 0xF0) << 4
        let hBlank = Int(bytes[offset + 3]) | Int(bytes[offset + 4] & 0x0F) << 8
        let height = Int(bytes[offset + 5]) | Int(bytes[offset + 7] & 0xF0) << 4
        let vBlank = Int(bytes[offset + 6]) | Int(bytes[offset + 7] & 0x0F) << 8
        let refresh = clock / Double((width + hBlank) * (height + vBlank))
        return Timing(width: width, height: height, refresh: refresh, pixelClock: clock)
    }

    private static func displayIDTiming(_ entry: [UInt8], clockUnit: Double) -> Timing {
        let value = { (i: Int) in Int(entry[i]) | Int(entry[i + 1]) << 8 }
        let clock = Double((Int(entry[0]) | Int(entry[1]) << 8 | Int(entry[2]) << 16) + 1) * clockUnit
        let width = value(4) + 1
        let hBlank = value(6) + 1
        let height = value(12) + 1
        let vBlank = value(14) + 1
        let refresh = clock / Double((width + hBlank) * (height + vBlank))
        return Timing(width: width, height: height, refresh: refresh, pixelClock: clock)
    }

    private static func fixChecksums(_ bytes: inout [UInt8]) {
        for block in 0..<(bytes.count / 128) {
            let start = block * 128
            let sum = bytes[start..<(start + 127)].reduce(0) { ($0 + Int($1)) & 0xFF }
            bytes[start + 127] = UInt8((256 - sum) & 0xFF)
        }
    }
}
