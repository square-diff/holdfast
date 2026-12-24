import CHoldfast
import CryptoKit
import Foundation
import os

/// Why a file could not be read or compared in full.
public enum FileProblem: String, Sendable, CaseIterable {
    case cloudOnly, noPermission, unreadable, changedWhileReading, resourceFork, otherDisk, badName
}

public enum HoldfastError: Error, Equatable {
    case cancelled
    case problem(FileProblem)
    case io(Int32)
    case placeOffline
    case overlapsPlace(String)
    case notEnoughSpace(needed: Int64)
    case noGoodCopy
    case editedSince
    case cannotShare(String)
    case catalog(String)
}

/// Progress and cancellation for one long-running operation. The interface polls it.
public final class Job: Sendable {
    public struct State: Sendable {
        public var step = ""
        public var files = 0
        public var bytes: Int64 = 0
        public var current = ""
        var cancelled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    public init() {}

    public var snapshot: State { state.withLock { $0 } }
    public var isCancelled: Bool { state.withLock { $0.cancelled } }
    public func cancel() { state.withLock { $0.cancelled = true } }

    func check() throws { if isCancelled { throw HoldfastError.cancelled } }
    func begin(_ step: String) { state.withLock { $0.step = step; $0.files = 0; $0.bytes = 0; $0.current = "" } }
    func start(_ path: String) { state.withLock { $0.current = path } }
    func finishFile() { state.withLock { $0.files += 1 } }
    func add(bytes: Int) { state.withLock { $0.bytes += Int64(bytes) } }
}

/// The parts of `stat` that tell whether a file is the same one, unedited.
struct FileStamp: Equatable, Sendable {
    var size: Int64
    var modified: Int64
    var changed: Int64
    var inode: UInt64
    var device: Int32

    init(_ s: stat) {
        size = s.st_size
        modified = Int64(s.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(s.st_mtimespec.tv_nsec)
        changed = Int64(s.st_ctimespec.tv_sec) &* 1_000_000_000 &+ Int64(s.st_ctimespec.tv_nsec)
        inode = s.st_ino
        device = s.st_dev
    }

    init(fd: Int32) throws {
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw HoldfastError.io(errno) }
        self.init(s)
    }
}

/// Owns a file descriptor.
final class OpenFile {
    let fd: Int32
    let info: stat

    /// Opens a regular file. Refuses symbolic links anywhere in the path.
    init(reading path: String) throws {
        fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.error(errno) }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw HoldfastError.io(EFTYPE)
        }
        info = s
        // Read what is on the disk, not what is still in memory.
        _ = fcntl(fd, F_NOCACHE, 1)
    }

    /// Creates a new file; fails if anything is already there.
    init(creating path: String) throws {
        fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HoldfastError.io(errno) }
        var s = stat()
        fstat(fd, &s)
        info = s
    }

    deinit { close(fd) }

    static func error(_ code: Int32) -> HoldfastError {
        switch code {
        case EACCES, EPERM: .problem(.noPermission)
        case EDEADLK: .problem(.cloudOnly)
        case EIO: .problem(.unreadable)
        default: .io(code)
        }
    }

    /// SHA-256 of the contents. Throws if the file changes while it is being read.
    func hash(_ job: Job) throws -> Data {
        var hasher = SHA256()
        let before = try FileStamp(fd: fd)
        var total: Int64 = 0
        try forEachChunk(job) { chunk in
            hasher.update(bufferPointer: chunk)
            total += Int64(chunk.count)
        }
        guard try FileStamp(fd: fd) == before, total == before.size else {
            throw HoldfastError.problem(.changedWhileReading)
        }
        return Data(hasher.finalize())
    }

    func forEachChunk(_ job: Job, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16384)
        defer { buffer.deallocate() }
        var offset: off_t = 0
        while true {
            try job.check()
            let count = pread(fd, buffer.baseAddress, buffer.count, offset)
            if count < 0 {
                if errno == EINTR { continue }
                throw Self.error(errno)
            }
            if count == 0 { return }
            try body(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            offset += off_t(count)
            job.add(bytes: count)
        }
    }

    func write(_ chunk: UnsafeRawBufferPointer) throws {
        var rest = chunk[...]
        while !rest.isEmpty {
            let count = Darwin.write(fd, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw HoldfastError.io(errno)
            }
            rest = rest.dropFirst(count)
        }
    }

    func sync() throws {
        // Some file systems (network, FAT) do not support F_FULLFSYNC.
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw HoldfastError.io(errno) }
    }
}

func hashFile(at path: String, _ job: Job) throws -> (hash: Data, stamp: FileStamp) {
    let file = try OpenFile(reading: path)
    let hash = try file.hash(job)
    return (hash, FileStamp(file.info))
}

func hasResourceFork(_ path: String) -> Bool {
    getxattr(path, XATTR_RESOURCEFORK_NAME, nil, 0, 0, XATTR_NOFOLLOW) > 0
}

func string(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
}

func hex(_ data: Data) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: data.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}

/// Can be run as a program. macOS can refuse to run copies made by a sandboxed app, so people are told about these.
public func isProgram(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o111 != 0
}

/// Exchanges what two names point at. False, with nothing changed, where the disk cannot do that.
/// The disk is asked first: on macOS 26, FAT32 reports a swap as done after overwriting the second file.
func swapNames(_ a: String, _ b: String) throws -> Bool {
    let disk = try URL(fileURLWithPath: a).resourceValues(forKeys: [.volumeSupportsSwapRenamingKey])
    guard disk.volumeSupportsSwapRenaming == true else { return false }
    if renamex_np(a, b, UInt32(RENAME_SWAP)) == 0 { return true }
    guard errno == ENOTSUP else { throw HoldfastError.io(errno) }
    return false
}

/// Renames without ever replacing a file.
func renameExclusively(_ old: String, to new: String) throws {
    if renamex_np(old, new, UInt32(RENAME_EXCL)) == 0 { return }
    // exFAT and FAT have no exclusive rename.
    guard errno == ENOTSUP else { throw HoldfastError.io(errno) }
    var info = stat()
    guard lstat(new, &info) != 0, errno == ENOENT else { throw HoldfastError.io(EEXIST) }
    guard rename(old, new) == 0 else { throw HoldfastError.io(errno) }
}

func canonicalPath(_ path: String) throws -> String {
    guard let resolved = realpath(path, nil) else { throw HoldfastError.io(errno) }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Whether nothing is stored under exactly this name any more. Unlike `lstat`, this is not fooled by a rename that only
/// changed capitals, or by a link where a folder used to be. False when it cannot be told.
func isGone(_ path: String) -> Bool {
    guard let actual = realpath(path, nil) else { return errno == ENOENT || errno == ENOTDIR }
    defer { free(actual) }
    var info = stat()
    return strcmp(actual, path) != 0 || (lstat(path, &info) == 0 && info.st_mode & S_IFMT != S_IFREG)
}

/// exFAT and FAT have no inodes, change times or extended attributes of their own; macOS makes them up.
func isFAT(_ path: String) -> Bool {
    var fs = statfs()
    guard statfs(path, &fs) == 0 else { return false }
    return ["exfat", "msdos"].contains(withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
}

func isInside(_ path: String, _ folder: String) -> Bool {
    path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
}

/// Lists every regular file under a folder without following links or leaving the disk.
enum Walker {
    struct Entry {
        var path: String
        var stamp: FileStamp
        /// Belongs to an app's own data (a package, a hidden folder, Library), so its files must not be replaced.
        var managed: Bool
    }

    enum Event {
        case file(Entry)
        /// `path` is a file that could not be used, or a folder that could not be opened.
        case problem(path: String, FileProblem, isFolder: Bool)
        case empty(path: String, FileStamp)
        case link
    }

    private static let systemFolders: Set<String> = [
        ".Spotlight-V100", ".fseventsd", ".Trashes", ".Trash", ".DocumentRevisions-V100", ".TemporaryItems",
    ]

    static func walk(_ root: String, _ job: Job, _ body: (Event) throws -> Void) throws {
        guard let start = strdup(root) else { throw HoldfastError.io(ENOMEM) }
        defer { free(start) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [start, nil]
        guard let tree = fts_open(&arguments, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else {
            throw HoldfastError.io(errno)
        }
        defer { fts_close(tree) }

        let hasAppleDoubles = isFAT(root)
        var device: dev_t?
        var managedLevel: Int?
        let prefix = root == "/" ? 1 : root.utf8.count + 1

        while true {
            try job.check()
            errno = 0
            guard let item = fts_read(tree) else {
                guard errno == 0 else { throw HoldfastError.io(errno) }
                return
            }
            let level = Int(item.pointee.fts_level)
            let kind = Int32(item.pointee.fts_info)
            if level == 0 {
                if kind == FTS_D { device = item.pointee.fts_statp.pointee.st_dev; continue }
                if kind == FTS_DP { continue }
                throw OpenFile.error(item.pointee.fts_errno == 0 ? ENOTDIR : item.pointee.fts_errno)
            }

            let full = item.pointee.fts_path!
            let valid = String(validatingCString: full + prefix)
            let path = valid ?? String(cString: full + prefix)
            let name = (path as NSString).lastPathComponent

            switch kind {
            case FTS_D:
                if systemFolders.contains(name) {
                    fts_set(tree, item, FTS_SKIP)
                } else if item.pointee.fts_statp.pointee.st_dev != device {
                    try body(.problem(path: path, .otherDisk, isFolder: true))
                    fts_set(tree, item, FTS_SKIP)
                } else if item.pointee.fts_statp.pointee.st_flags & UInt32(SF_DATALESS) != 0 {
                    try body(.problem(path: path, .cloudOnly, isFolder: true))
                    fts_set(tree, item, FTS_SKIP)
                } else if managedLevel == nil, isManagedFolder(name, String(cString: full)) {
                    managedLevel = level
                }
            case FTS_DP:
                if managedLevel == level { managedLevel = nil }
            case FTS_F:
                let info = item.pointee.fts_statp.pointee
                if name == ".DS_Store" || name == ".localized" || (hasAppleDoubles && isAppleDouble(name, full)) { continue }
                if valid == nil {
                    try body(.problem(path: path, .badName, isFolder: false))
                } else if info.st_flags & UInt32(SF_DATALESS) != 0 {
                    try body(.problem(path: path, .cloudOnly, isFolder: false))
                } else if info.st_size == 0 {
                    // An old Mac file can keep everything in its resource fork and look empty.
                    try body(hasResourceFork(String(cString: full))
                        ? .problem(path: path, .resourceFork, isFolder: false) : .empty(path: path, FileStamp(info)))
                } else {
                    try body(.file(Entry(path: path, stamp: FileStamp(info), managed: managedLevel != nil)))
                }
            case FTS_SL, FTS_SLNONE:
                try body(.link)
            case FTS_DNR, FTS_ERR, FTS_NS, FTS_DC:
                let problem: FileProblem = switch OpenFile.error(item.pointee.fts_errno) {
                case .problem(let p): p
                default: .unreadable
                }
                if managedLevel == level { managedLevel = nil }
                try body(.problem(path: path, problem, isFolder: true))
            default:
                break // sockets, pipes and devices hold no contents
            }
        }
    }

    private static func isManagedFolder(_ name: String, _ path: String) -> Bool {
        if name.hasPrefix(".") || name == "Library" { return true }
        guard name.contains(".") else { return false }
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
    }

    /// "._name" beside "name" holds that file's attributes on drives that cannot store them. The attributes are read through "name".
    private static func isAppleDouble(_ name: String, _ path: UnsafePointer<CChar>) -> Bool {
        guard name.hasPrefix("._") else { return false }
        let full = String(cString: path) as NSString
        let sibling = (full.deletingLastPathComponent as NSString).appendingPathComponent(String(name.dropFirst(2)))
        return access(sibling, F_OK) == 0
    }
}
