import CHoldfast
import Foundation
import UniformTypeIdentifiers

public struct DuplicateFile: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var place: String
    public var path: String
}

/// Files with identical contents on one volume.
public struct DuplicateGroup: Sendable, Identifiable {
    public var id: Data
    public var size: Int64
    public var files: [DuplicateFile]
    /// Space that sharing would free, counting what clones already share.
    public var reclaimable: Int64
}

public struct ShareResult: Sendable {
    public var shared = 0
    public var bytes: Int64 = 0
    public var skipped: [String] = []
}

extension Engine {
    /// Groups of identical files that could share storage, biggest saving first.
    public func duplicates(_ job: Job) throws -> [DuplicateGroup] {
        job.begin("Looking for identical files")
        var groups: [DuplicateGroup] = []
        for (_, places) in Dictionary(grouping: try places(), by: \.volume) {
            let online = places.compactMap { place in root(of: place).map { (place, $0) } }.filter { _, root in
                (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning) == true
            }
            guard !online.isEmpty else { continue }
            let roots = Dictionary(uniqueKeysWithValues: online.map { ($0.0.id, $0) })
            let ids = roots.keys.map(String.init).joined(separator: ",")
            let filter = "place IN (\(ids)) AND managed=0 AND damaged=0"
            // shortcut: only the 500 largest candidates are examined; page through them if that ever hides real savings.
            let hashes = try catalog.query("""
                SELECT hash FROM files WHERE \(filter) GROUP BY hash HAVING count(DISTINCT inode)>1
                ORDER BY size*(count(DISTINCT inode)-1) DESC LIMIT 500
                """) { $0.blob(0) }
            for hash in hashes {
                try job.check()
                let rows = try catalog.query("SELECT \(Catalog.fileColumns) FROM files f WHERE hash=? AND \(filter) GROUP BY inode ORDER BY path",
                                             [.blob(hash)], Catalog.file)
                let files = rows.compactMap { row in
                    roots[row.place].map { DuplicateFile(id: row.id, place: $0.0.name, path: $0.1 + "/" + row.path) }
                }.filter { !isCheckedOnOpening($0.path) }
                let own = files.map { hf_private_size($0.path) }.filter { $0 >= 0 }
                let reclaimable = own.reduce(0, +) - (own.max() ?? 0)
                if files.count > 1, reclaimable > 0 {
                    groups.append(DuplicateGroup(id: hash, size: rows[0].size, files: files, reclaimable: reclaimable))
                }
                job.finishFile()
            }
        }
        return groups.sorted { $0.reclaimable > $1.reclaimable }
    }

    /// Makes every file in each group share the first one's storage. All files stay where they are.
    public func share(_ groups: [DuplicateGroup], _ job: Job) throws -> ShareResult {
        job.begin("Sharing storage")
        var result = ShareResult()
        for group in groups {
            // Start from a file that owns its blocks; the rest become clones of it.
            let sizes = group.files.map { (file: $0, own: hf_private_size($0.path)) }
            guard let keeper = sizes.max(by: { $0.own < $1.own })?.file else { continue }
            for (file, own) in sizes where file != keeper && own > 0 {
                try job.check()
                job.start(file.path)
                do {
                    let stamp = try shareStorage(of: keeper.path, with: file.path, job)
                    try catalog.run("UPDATE files SET size=?,modified=?,changed=?,inode=?,verified=? WHERE id=?",
                                    [.int(stamp.size), .int(stamp.modified), .int(stamp.changed),
                                     .int(Int64(bitPattern: stamp.inode)), .date(Date()), .int(file.id)])
                    result.shared += 1
                    result.bytes += own
                } catch HoldfastError.cancelled {
                    throw HoldfastError.cancelled
                } catch {
                    result.skipped.append(file.path)
                }
                job.finishFile()
            }
        }
        return result
    }
}

/// Replaces `path` with a clone of `keeper` that keeps `path`'s own dates, permissions and attributes.
/// Nothing is replaced unless both files are byte-for-byte equal, and still untouched at the moment of the swap.
func shareStorage(of keeper: String, with path: String, _ job: Job) throws -> FileStamp {
    let source = try OpenFile(reading: keeper)
    let old = try OpenFile(reading: path)
    let sourceStamp = FileStamp(source.info), oldStamp = FileStamp(old.info)
    let special = UInt32(UF_IMMUTABLE | UF_APPEND | UF_COMPRESSED) | UInt32(bitPattern: SF_IMMUTABLE | SF_APPEND)
    guard sourceStamp.device == oldStamp.device, sourceStamp.inode != oldStamp.inode, sourceStamp.size == oldStamp.size else {
        throw HoldfastError.cannotShare("The files are not two separate files on one disk.")
    }
    guard old.info.st_nlink == 1, old.info.st_uid == getuid(), (old.info.st_flags | source.info.st_flags) & special == 0,
          !isCheckedOnOpening(path) else {
        throw HoldfastError.cannotShare("The file is locked, linked, compressed or a program.")
    }
    // An app may have a recently saved file open, and would keep writing to the replaced one.
    guard Date().timeIntervalSince1970 - Double(old.info.st_mtimespec.tv_sec) > 3600 else {
        throw HoldfastError.cannotShare("The file was changed in the last hour.")
    }
    guard try contentsEqual(source, old, job) else { throw HoldfastError.cannotShare("The contents differ.") }
    // The keeper may have been saved moments ago. It must be on the disk before the other file's own data goes.
    try source.sync()

    let temporary = (path as NSString).deletingLastPathComponent + "/.holdfast-" + UUID().uuidString
    guard fclonefileat(source.fd, AT_FDCWD, temporary, 0) == 0 else { throw HoldfastError.io(errno) }
    var cloned = stat()
    guard lstat(temporary, &cloned) == 0 else { throw HoldfastError.io(errno) }
    do {
        // Reopened for writing: a clone starts with the keeper's permissions, which may be read-only.
        chmod(temporary, 0o600)
        let clone = try OpenFile(reading: temporary)
        try removeAttributes(clone)
        try copyMetadata(from: old, to: clone)
        // The clone was taken from an unlocked file: make sure it was not edited between comparing and cloning.
        guard try FileStamp(fd: source.fd) == sourceStamp, try FileStamp(fd: old.fd) == oldStamp else {
            throw HoldfastError.problem(.changedWhileReading)
        }
        guard renameatx_np(AT_FDCWD, temporary, AT_FDCWD, path, UInt32(RENAME_SWAP)) == 0 else { throw HoldfastError.io(errno) }
        let cloneStamp = try FileStamp(fd: clone.fd)

        // `temporary` now names whatever was at `path`. Only remove it if it is the very file that was compared.
        var swapped = stat()
        let now = lstat(temporary, &swapped) == 0 ? FileStamp(swapped) : nil
        guard let now, now.inode == oldStamp.inode, now.size == oldStamp.size, now.modified == oldStamp.modified else {
            _ = renameatx_np(AT_FDCWD, temporary, AT_FDCWD, path, UInt32(RENAME_SWAP))
            throw HoldfastError.problem(.changedWhileReading)
        }
        unlink(temporary)
        return cloneStamp
    } catch {
        // Only ever remove the clone, never a file that was swapped out.
        var info = stat()
        if lstat(temporary, &info) == 0, info.st_ino == cloned.st_ino { unlink(temporary) }
        throw error
    }
}

/// macOS puts a quarantine mark on files a sandboxed app writes. Documents still open normally with it, but
/// programs, installers and disk images may not, so those are left alone.
private func isCheckedOnOpening(_ path: String) -> Bool {
    if isProgram(path) { return true }
    guard let type = UTType(filenameExtension: (path as NSString).pathExtension) else { return false }
    let checked = [.executable, .shellScript, .diskImage, .application, UTType("com.apple.installer-package-archive")]
    return checked.contains { $0.map(type.conforms) ?? false }
}

private func contentsEqual(_ a: OpenFile, _ b: OpenFile, _ job: Job) throws -> Bool {
    let size = 1 << 20
    let left = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16384)
    let right = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16384)
    defer { left.deallocate(); right.deallocate() }
    func fill(_ file: OpenFile, _ buffer: UnsafeMutableRawPointer, _ offset: off_t) throws -> Int {
        var filled = 0
        while filled < size {
            let count = pread(file.fd, buffer + filled, size - filled, offset + off_t(filled))
            if count < 0 {
                if errno == EINTR { continue }
                throw OpenFile.error(errno)
            }
            if count == 0 { break }
            filled += count
        }
        return filled
    }
    var offset: off_t = 0
    while true {
        try job.check()
        let count = try fill(a, left, offset)
        guard try fill(b, right, offset) == count, memcmp(left, right, count) == 0 else { return false }
        if count < size { return true }
        offset += off_t(count)
        job.add(bytes: count)
    }
}

private func removeAttributes(_ file: OpenFile) throws {
    let length = flistxattr(file.fd, nil, 0, 0)
    guard length > 0 else { return }
    var names = [CChar](repeating: 0, count: length)
    let count = flistxattr(file.fd, &names, length, 0)
    guard count >= 0 else { throw HoldfastError.io(errno) }
    for name in names[..<count].split(separator: 0) {
        // System-protected attributes cannot be removed; fcopyfile overwrites what it can.
        _ = fremovexattr(file.fd, Array(name) + [0], 0)
    }
}

/// Copies dates, permissions, access lists and extended attributes.
func copyMetadata(from source: OpenFile, to target: OpenFile) throws {
    guard fcopyfile(source.fd, target.fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw HoldfastError.io(errno) }
    _ = hf_set_creation_time(target.fd, source.info.st_birthtimespec)
}
