import Foundation
import IOKit
import SystemConfiguration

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

    /// The host in "//user:password@host:port/share" or "host:/path", lowercased.
    static func server(in source: String) -> String {
        var host = source[...]
        if host.hasPrefix("//") {
            host = host.dropFirst(2).prefix { $0 != "/" }
            if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
        } else if let end = host.range(of: ":/") {
            host = host[..<end.lowerBound]
        } else {
            return ""
        }
        if host.hasPrefix("[") { host = host.dropFirst().prefix { $0 != "]" } }
        else if host.filter({ $0 == ":" }).count == 1 { host = host.prefix { $0 != ":" } }
        return (host.removingPercentEncoding ?? String(host)).lowercased()
    }

    static func isThisMac(_ server: String) -> Bool {
        func short(_ name: String) -> String {
            var name = name.lowercased()
            for suffix in [".", "._smb._tcp.local", "._afpovertcp._tcp.local", ".local"] where name.hasSuffix(suffix) {
                name.removeLast(suffix.count)
            }
            return name
        }
        var names: Set<String> = ["localhost", "::1"]
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String? { names.insert(short(name)) }
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? { names.insert(short(name)) }
        var buffer = [CChar](repeating: 0, count: 256)
        if gethostname(&buffer, buffer.count - 1) == 0 { names.insert(short(string(buffer))) }

        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            defer { freeifaddrs(list) }
            for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
                guard let address = item?.pointee.ifa_addr else { continue }
                if getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    names.insert(string(buffer).lowercased())
                }
            }
        }
        return server.hasPrefix("127.") || names.contains(short(server))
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
            let format = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let server = Self.server(in: source)
            // Two shares of one server are one place to lose. A share of this very Mac, or a file system made up by
            // an app (an encrypted vault, a cloud mount), may be stored on the drive it seems separate from.
            key = "network:" + server
            provable = ["smbfs", "afpfs", "nfs"].contains(format) && !server.isEmpty && !Self.isThisMac(server)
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
