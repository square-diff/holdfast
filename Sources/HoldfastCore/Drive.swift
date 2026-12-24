import Foundation
import IOKit

/// Which volume, and which physical drive, a folder is on.
struct Drive: Equatable, Sendable {
    /// Identifies the volume across restarts and reconnects.
    var volume: String
    /// Identifies the physical drive. Partitions of one drive share it.
    var key: String
    /// False for disk images and anything unidentified: those can live on the very drive they seem separate from.
    var provable: Bool

    static func isSeparate(_ a: Drive, _ b: Drive) -> Bool {
        a.provable && b.provable && a.key != b.key && a.volume != b.volume
    }

    init(volume: String, key: String, provable: Bool) {
        (self.volume, self.key, self.provable) = (volume, key, provable)
    }

    init(containing path: String) throws {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { throw HoldfastError.io(errno) }
        let source = withUnsafeBytes(of: fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let uuid = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        volume = uuid ?? source

        guard fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
            // "//user@server/share": two shares of one server are one place to lose.
            let server = URL(string: "smb:" + source)?.host ?? source.split(separator: ":").first.map(String.init) ?? source
            (key, provable) = ("network:" + server.lowercased(), true)
            return
        }

        let name = source.replacingOccurrences(of: "/dev/", with: "")
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        guard entry != 0 else {
            (key, provable) = ("unknown", false)
            return
        }
        defer { IOObjectRelease(entry) }

        func parentProperty(_ name: String) -> Any? {
            IORegistryEntrySearchCFProperty(entry, kIOServicePlane, name as CFString, kCFAllocatorDefault,
                                            IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively))
        }
        let connection = parentProperty("Protocol Characteristics") as? [String: Any]
        let link = connection?["Physical Interconnect"] as? String
        if link == nil || link == "Virtual Interface" {
            (key, provable) = ("image", false)
        } else if connection?["Physical Interconnect Location"] as? String == "Internal" {
            (key, provable) = ("internal", true)
        } else {
            let device = parentProperty("Device Characteristics") as? [String: Any]
            let serial = (parentProperty("USB Serial Number") ?? device?["Serial Number"]) as? String
            // Drives without a serial number share one key: separate from the Mac's own, not provably from each other.
            (key, provable) = ("external:" + (serial?.trimmingCharacters(in: .whitespaces) ?? ""), true)
        }
    }
}
