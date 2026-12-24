import CHoldfast
import Foundation

public struct ScanSummary: Sendable, Equatable {
    public var read = 0
    public var unchanged = 0
    public var newlyDamaged = 0
    public var problems = 0
}

public struct PlaceSummary: Sendable, Equatable {
    public var files = 0
    public var bytes: Int64 = 0
    /// Files with no known copy on a separate drive.
    public var single = 0
    public var singleBytes: Int64 = 0
    public var damaged = 0
    public var problems = 0
    public init() {}
}

public struct ProblemFile: Sendable, Hashable, Identifiable {
    public var place: Int64
    public var path: String
    public var reason: FileProblem
    public var id: String { "\(place)/\(path)" }
}

/// Everything Holdfast does to files. Calls block, so run them off the main thread; one long job at a time.
public final class Engine: Sendable {
    /// Turns a saved bookmark into a folder this process may use, or nil if it is not connected.
    public typealias Locate = @Sendable (Place) -> String?

    let catalog: Catalog
    let locate: Locate
    let recoveryFolder: URL
    /// Replaced in tests, which cannot plug in a second drive.
    let driveOf: @Sendable (String) throws -> Drive

    public convenience init(storage: URL, locate: @escaping Locate) throws {
        try self.init(storage: storage, locate: locate, driveOf: Drive.init(containing:))
    }

    init(storage: URL, locate: @escaping Locate, driveOf: @escaping @Sendable (String) throws -> Drive) throws {
        self.driveOf = driveOf
        recoveryFolder = storage.appendingPathComponent("Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryFolder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        catalog = try Catalog(at: storage.appendingPathComponent("Catalog.sqlite"))
        self.locate = locate
        let code = hf_never_download_placeholders()
        guard code == 0 else { throw HoldfastError.io(code) }
    }

    // MARK: Places

    public func places() throws -> [Place] { try catalog.places() }

    @discardableResult
    public func addPlace(path: String, bookmark: Data) throws -> Place {
        let path = try canonicalPath(path)
        let drive = try driveOf(path)
        // One file listed twice would look like two copies.
        for other in try places() where other.volume == drive.volume {
            let otherPath = root(of: other) ?? other.path
            if isInside(path, otherPath) || isInside(otherPath, path) { throw HoldfastError.overlapsPlace(other.name) }
        }
        let name = FileManager.default.displayName(atPath: path)
        try catalog.run("INSERT INTO places(name,path,bookmark,volume,drive,provable) VALUES(?,?,?,?,?,?)",
                        [.text(name), .text(path), .blob(bookmark), .text(drive.volume), .text(drive.key), .bool(drive.provable)])
        guard let place = try places().max(by: { $0.id < $1.id }) else { throw HoldfastError.catalog("The place was not saved.") }
        return place
    }

    /// Forgets a place. Its files are not touched.
    public func removePlace(_ place: Place) throws {
        try catalog.run("DELETE FROM places WHERE id=?", [.int(place.id)])
        try removeUnusedRecoveryData()
    }

    public func updateBookmark(_ place: Place, _ bookmark: Data) throws {
        try catalog.run("UPDATE places SET bookmark=? WHERE id=?", [.blob(bookmark), .int(place.id)])
    }

    public func setKeepsRecoveryData(_ place: Place, _ on: Bool) throws {
        try catalog.run("UPDATE places SET recovery=? WHERE id=?", [.bool(on), .int(place.id)])
        if !on { try removeUnusedRecoveryData() }
    }

    /// The place's folder, only if it is connected and still on the volume it was added from.
    func root(of place: Place) -> String? {
        guard let path = locate(place), let real = try? canonicalPath(path),
              let drive = try? driveOf(real), drive.volume == place.volume else { return nil }
        return real
    }

    public func isOnline(_ place: Place) -> Bool { root(of: place) != nil }

    public func summary(of place: Place) throws -> PlaceSummary {
        var result = PlaceSummary()
        try catalog.query("SELECT count(*), total(size), total(damaged) FROM files WHERE place=?", [.int(place.id)]) {
            result.files = Int($0.int(0)); result.bytes = $0.int(1); result.damaged = Int($0.int(2))
        }
        try catalog.query("""
            SELECT count(*), total(size) FROM files WHERE place=?1 AND NOT (?2 AND hash IN (
              SELECT o.hash FROM files o JOIN places p ON p.id=o.place
              WHERE o.damaged=0 AND p.provable AND p.drive<>?3 AND p.volume<>?4))
            """, [.int(place.id), .bool(place.driveProvable), .text(place.driveKey), .text(place.volume)]) {
            result.single = Int($0.int(0)); result.singleBytes = $0.int(1)
        }
        try catalog.query("SELECT count(*) FROM problems WHERE place=?", [.int(place.id)]) { result.problems = Int($0.int(0)) }
        return result
    }

    public func problems(in place: Place) throws -> [ProblemFile] {
        try catalog.query("SELECT place,path,reason FROM problems WHERE place=? ORDER BY path LIMIT 1000", [.int(place.id)]) {
            ProblemFile(place: $0.int(0), path: $0.text(1), reason: FileProblem(rawValue: $0.text(2)) ?? .unreadable)
        }
    }

    // MARK: Scanning

    /// Brings the catalog up to date. With `verify`, re-reads every file instead of only new and edited ones.
    @discardableResult
    public func scan(_ place: Place, verify: Bool, _ job: Job) throws -> ScanSummary {
        guard let root = root(of: place) else { throw HoldfastError.placeOffline }
        let drive = try driveOf(root)
        try catalog.run("UPDATE places SET path=?, drive=?, provable=? WHERE id=?",
                        [.text(root), .text(drive.key), .bool(drive.provable), .int(place.id)])
        job.begin(verify ? "Reading every file" : "Looking for changes")

        let pass = try catalog.query("SELECT coalesce(max(seen),0)+1 FROM files WHERE place=?", [.int(place.id)]) { $0.int(0) }[0]
        let onFAT = isFAT(root)
        var summary = ScanSummary()
        var problems: [(path: String, reason: FileProblem)] = []
        var unreadFolders: Set<PathKey> = []
        var unreadable: [Int64] = []

        try Walker.walk(root, job) { event in
            switch event {
            case .file(let entry):
                job.start(entry.path)
                if let problem = try scan(entry, in: place, root: root, verify: verify, pass: pass, onFAT: onFAT, &summary, &unreadable, job) {
                    problems.append((entry.path, problem))
                }
                job.finishFile()
            case .problem(let path, let reason, let isFolder):
                problems.append((path, reason))
                if isFolder { unreadFolders.insert(PathKey(path)) }
            case .empty(let path, let stamp):
                guard let known = try known(path, stamp, in: place, root: root, pass: pass, onFAT: onFAT) else { break }
                if known.isUnedited(stamp, onFAT: onFAT) {
                    // Emptied without its date changing: damage, not an edit.
                    if !known.damaged { summary.newlyDamaged += 1 }
                    try catalog.run("UPDATE files SET damaged=1, seen=? WHERE id=?", [.int(pass), .int(known.id)])
                } else {
                    try catalog.run("DELETE FROM files WHERE id=?", [.int(known.id)])
                }
            case .link:
                break
            }
        }

        // Forget only files that are provably gone: not ones in folders that could not be read, or on a drive that dropped out.
        let gone = try catalog.query("SELECT id,path FROM files WHERE place=? AND seen<>?", [.int(place.id), .int(pass)]) { ($0.int(0), $0.text(1)) }
            .filter { _, path in
                var folder = path as NSString
                while folder.length > 0 {
                    if unreadFolders.contains(PathKey(folder as String)) { return false }
                    folder = folder.deletingLastPathComponent as NSString
                }
                return isGone(root + "/" + path)
            }
        // A drive pulled out mid-scan must not look like a folder whose files were all deleted.
        guard self.root(of: place) == root else { throw HoldfastError.placeOffline }
        summary.problems = problems.count
        try catalog.transaction {
            for (id, _) in gone { try catalog.run("DELETE FROM files WHERE id=?", [.int(id)]) }
            for id in unreadable { try catalog.run("UPDATE files SET damaged=1 WHERE id=?", [.int(id)]) }
            try catalog.run("DELETE FROM problems WHERE place=?", [.int(place.id)])
            for problem in problems {
                try catalog.run("INSERT INTO problems VALUES(?,?,?)",
                                [.int(place.id), .text(problem.path), .text(problem.reason.rawValue)])
            }
            let now = Value.date(Date())
            try catalog.run("UPDATE places SET scanned=?, verified=CASE WHEN ? THEN ? ELSE verified END WHERE id=?",
                            [now, .bool(verify), now, .int(place.id)])
        }

        if try places().first(where: { $0.id == place.id })?.keepsRecoveryData == true {
            try updateRecoveryData(for: place, root: root, verify: verify, job)
        }
        try removeUnusedRecoveryData()
        return summary
    }

    /// The catalog's record of a file, following it if it was renamed or moved within the place.
    private func known(_ path: String, _ stamp: FileStamp, in place: Place, root: String, pass: Int64, onFAT: Bool) throws -> FileRow? {
        if let row = try catalog.file(place: place.id, path: path) { return row }
        if onFAT { return nil }
        let moved = try catalog.query("""
            SELECT \(Catalog.fileColumns) FROM files f WHERE place=? AND inode=? AND modified=? AND seen<>?
            """, [.int(place.id), .int(Int64(bitPattern: stamp.inode)), .int(stamp.modified), .int(pass)], Catalog.file)
            // If the old name still exists, this is another link to the file, not a move.
            .first { isGone(root + "/" + $0.path) }
        guard var moved else { return nil }
        try catalog.run("UPDATE files SET path=? WHERE id=?", [.text(path), .int(moved.id)])
        moved.path = path
        return moved
    }

    /// Returns the problem, if the file could not be read.
    private func scan(_ entry: Walker.Entry, in place: Place, root: String, verify: Bool, pass: Int64, onFAT: Bool,
                      _ summary: inout ScanSummary, _ unreadable: inout [Int64], _ job: Job) throws -> FileProblem? {
        let known = try known(entry.path, entry.stamp, in: place, root: root, pass: pass, onFAT: onFAT)
        if !verify, let known, known.size == entry.stamp.size, known.modified == entry.stamp.modified,
           known.changed == entry.stamp.changed, known.inode == entry.stamp.inode {
            try catalog.run("UPDATE files SET seen=?, managed=? WHERE id=?", [.int(pass), .bool(entry.managed), .int(known.id)])
            summary.unchanged += 1
            return nil
        }
        do {
            let (hash, stamp) = try hashFile(at: root + "/" + entry.path, job)
            summary.read += 1
            // Judge by the stamp of what was read, not of what was listed a moment earlier.
            // The size may differ: file system damage often cuts files short.
            if let known, known.hash != hash, known.isUnedited(stamp, onFAT: onFAT) {
                if !known.damaged { summary.newlyDamaged += 1 }
                try catalog.run("UPDATE files SET damaged=1, seen=? WHERE id=?", [.int(pass), .int(known.id)])
            } else {
                try catalog.record(place: place.id, path: entry.path, stamp: stamp, hash: hash, managed: entry.managed, seen: pass)
            }
            return nil
        } catch let error as HoldfastError {
            let problem: FileProblem
            switch error {
            case .problem(let p): problem = p
            case .io(ENOENT): return nil // deleted since it was listed, or the drive dropped out; settled after the walk
            case .io: problem = .unreadable
            default: throw error
            }
            // Reads also fail when the drive is pulled out; that says nothing about the file.
            guard self.root(of: place) == root else { throw HoldfastError.placeOffline }
            // The disk refusing to return an unedited file is damage too, and can be repaired the same way.
            // Recorded only once the scan has finished with the drive still there.
            if error == .problem(.unreadable), let known, known.isUnedited(entry.stamp, onFAT: onFAT) {
                if !known.damaged { summary.newlyDamaged += 1 }
                unreadable.append(known.id)
            }
            return problem
        }
    }

    // MARK: Recovery data

    func recoveryURL(_ hash: Data) -> URL {
        let name = hex(hash)
        return recoveryFolder.appendingPathComponent(String(name.prefix(2)), isDirectory: true)
            .appendingPathComponent(name + ".recovery")
    }

    private func updateRecoveryData(for place: Place, root: String, verify: Bool, _ job: Job) throws {
        job.begin("Making recovery data")
        let files = try catalog.query("SELECT \(Catalog.fileColumns) FROM files f WHERE place=? AND damaged=0 GROUP BY hash",
                                      [.int(place.id)], Catalog.file)
        for file in files {
            try job.check()
            job.start(file.path)
            let url = recoveryURL(file.hash)
            var usable = FileManager.default.fileExists(atPath: url.path)
            if usable, verify {
                usable = (try? RecoveryFile.isIntact(at: url, expected: file.hash) { job.isCancelled }) ?? false
                try job.check()
            }
            if usable {
                job.finishFile()
                continue
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            do {
                let source = try OpenFile(reading: root + "/" + file.path)
                try RecoveryFile.create(for: source.fd, expected: file.hash, at: url) { job.isCancelled }
                job.add(bytes: Int(file.size))
            } catch RecoveryError.cancelled {
                throw HoldfastError.cancelled
            } catch RecoveryError.io(ENOSPC) {
                throw HoldfastError.io(ENOSPC)
            } catch {
                // The file changed or became unreadable since the scan; the next scan deals with it.
            }
            job.finishFile()
        }
    }

    /// Deletes recovery data (Holdfast's own files) for contents that no protected place holds any more.
    func removeUnusedRecoveryData() throws {
        let needed = Set(try catalog.query("""
            SELECT DISTINCT hash FROM files f JOIN places p ON p.id=f.place WHERE p.recovery=1
            """) { hex($0.blob(0)) + ".recovery" })
        guard let all = FileManager.default.enumerator(at: recoveryFolder, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in all where url.pathExtension == "recovery" && !needed.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Bytes used by recovery data.
    public func recoveryDataSize() -> Int64 {
        guard let all = FileManager.default.enumerator(at: recoveryFolder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        return all.reduce(0) { sum, item in
            sum + Int64((try? (item as? URL)?.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
    }

    // MARK: Checksums

    /// A list any `shasum -a 256 -c` can check without Holdfast. Run it from inside the place's folder.
    public func checksumList(for place: Place) throws -> String {
        try catalog.query("SELECT hash,path FROM files WHERE place=? ORDER BY path", [.int(place.id)]) { row in
            let path = row.text(1)
            let hash = hex(row.blob(0))
            guard path.contains(where: { $0 == "\\" || $0 == "\n" }) else { return "\(hash)  \(path)\n" }
            // The format's own escaping: a leading backslash, then \\ and \n.
            return "\\\(hash)  " + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n") + "\n"
        }.joined()
    }
}
