import Foundation
import IOKit

/// Wraps the private IOAVService functions in IOKit. Apple Silicon Macs use them
/// to read and override the EDID of external displays.
///
/// Signatures were worked out from how BetterDisplay calls them:
///   IOAVServiceSetVirtualEDIDMode(service, &mode /* 1 = on */, edid)  -> apply
///   IOAVServiceSetVirtualEDIDMode(service, NULL, NULL)                  -> clear
/// The override lives in macOS memory only. Nothing is written to the monitor.
enum IOAV {
    private typealias CreateWithService = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias CopyEDID = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias SetVirtualEDIDMode = @convention(c) (CFTypeRef, UnsafeMutablePointer<UInt32>?, CFData?) -> IOReturn

    private struct Functions {
        let create: CreateWithService
        let copyEDID: CopyEDID
        let setVirtualEDIDMode: SetVirtualEDIDMode
    }

    /// Nil when a macOS update removed one of the private functions.
    private static let functions: Functions? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create = dlsym(handle, "IOAVServiceCreateWithService"),
              let copy = dlsym(handle, "IOAVServiceCopyEDID"),
              let setVirtual = dlsym(handle, "IOAVServiceSetVirtualEDIDMode")
        else { return nil }
        return Functions(
            create: unsafeBitCast(create, to: CreateWithService.self),
            copyEDID: unsafeBitCast(copy, to: CopyEDID.self),
            setVirtualEDIDMode: unsafeBitCast(setVirtual, to: SetVirtualEDIDMode.self)
        )
    }()

    static var isAvailable: Bool { functions != nil }

    /// One external display connection that has a monitor attached.
    struct Port {
        let registryPath: String
        let service: CFTypeRef
        /// The EDID macOS uses now. This is the override when one is active.
        let edid: Data

        var productKey: String { EDID.productKey(edid) }
        var name: String { EDID.name(edid) ?? productKey }
    }

    static func externalPorts() -> [Port] {
        guard let fns = functions else { return [] }
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }

        var ports: [Port] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            guard location == "External",
                  let service = fns.create(kCFAllocatorDefault, entry)?.takeRetainedValue()
            else { continue }

            // A port without a monitor has no EDID. Skip it.
            var edidRef: Unmanaged<CFData>?
            guard fns.copyEDID(service, &edidRef) == kIOReturnSuccess,
                  let edid = edidRef?.takeRetainedValue() as Data?,
                  edid.count >= 128
            else { continue }

            var path = [CChar](repeating: 0, count: 512)
            IORegistryEntryGetPath(entry, kIOServicePlane, &path)
            ports.append(Port(registryPath: String(cString: path), service: service, edid: edid))
        }
        return ports
    }

    static func setVirtualEDID(_ edid: Data, on port: Port) -> IOReturn {
        var mode: UInt32 = 1
        return functions!.setVirtualEDIDMode(port.service, &mode, edid as CFData)
    }

    static func clearVirtualEDID(on port: Port) -> IOReturn {
        functions!.setVirtualEDIDMode(port.service, nil, nil)
    }
}
