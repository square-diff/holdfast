import Foundation

public enum CopyStatus: Sendable, Equatable {
    /// A copy on a separate physical drive, re-read during this check.
    case separateDrive(place: String, path: String)
    /// A copy re-read during this check, but on the same drive or one that can't be proved separate.
    case sameDrive(place: String, path: String)
    /// The only known copies are on places that are not connected.
    case needsDrive(place: String, verified: Date)
    case onlyHere
}

public struct CheckedFile: Sendable, Identifiable {
    public var path: String
    public var size: Int64
    public var status: CopyStatus
    var stamp: FileStamp
    var hash: Data
    public var id: String { path }
}

public enum Verdict: Sendable, Equatable {
    case safe, onlyHere, unreadable, needsDrive, sameDrive, nothingToCheck
}

/// The answer to "Can I delete this?" for one folder at one moment.
public struct CheckReport: Sendable {
    public var folder: String
    public var finished: Date
    public var files: [CheckedFile]
    public var problems: [ProblemFile]
    public var links: Int
    public var emptyFiles: Int

    /// The least reassuring fact wins.
    public var verdict: Verdict {
        if files.contains(where: { $0.status == .onlyHere }) { return .onlyHere }
        if !problems.isEmpty { return .unreadable }
        if files.contains(where: { if case .needsDrive = $0.status { true } else { false } }) { return .needsDrive }
        if files.contains(where: { if case .sameDrive = $0.status { true } else { false } }) { return .sameDrive }
        return files.isEmpty ? .nothingToCheck : .safe
    }

    public var name: String { (folder as NSString).lastPathComponent }
}

public struct RescueResult: Sendable {
    public var report: CheckReport
    public var folder: String
    public var copied: Int
    public var failed: [String]
}

extension Engine {
    /// Reads every file in the folder, then re-reads a copy of each one somewhere else.
    public func check(folder: String, _ job: Job) throws -> CheckReport {
        let folder = try canonicalPath(folder)
        let drive = try driveOf(folder)
        var report = CheckReport(folder: folder, finished: Date(), files: [], problems: [], links: 0, emptyFiles: 0)
        func problem(_ path: String, _ reason: FileProblem) {
            report.problems.append(ProblemFile(place: 0, path: path, reason: reason))
        }

        job.begin("Reading \((folder as NSString).lastPathComponent)")
        try Walker.walk(folder, job) { event in
            switch event {
            case .link: report.links += 1
            case .empty: report.emptyFiles += 1
            case .problem(let path, let reason, _): problem(path, reason)
            case .file(let entry):
                job.start(entry.path)
                let full = folder + "/" + entry.path
                do {
                    let (hash, stamp) = try hashFile(at: full, job)
                    if hasResourceFork(full) {
                        problem(entry.path, .resourceFork)
                    } else {
                        report.files.append(CheckedFile(path: entry.path, size: stamp.size, status: .onlyHere, stamp: stamp, hash: hash))
                    }
                } catch HoldfastError.cancelled {
                    throw HoldfastError.cancelled
                } catch HoldfastError.problem(let reason) {
                    problem(entry.path, reason)
                } catch {
                    problem(entry.path, .unreadable)
                }
                job.finishFile()
            }
        }

        job.begin("Re-reading the copies")
        let here = Set(report.files.map { Identity($0.stamp) })
        var places: [Int64: (place: Place, root: String?)] = [:]
        for place in try catalog.places() { places[place.id] = (place, root(of: place)) }
        var known: [Data: CopyStatus] = [:]
        for index in report.files.indices {
            let file = report.files[index]
            let status = try known[file.hash] ?? findCopy(of: file, notIn: folder, on: drive, here, places, job)
            known[file.hash] = status
            report.files[index].status = status
            job.finishFile()
        }

        // The folder may have been in use all this time. Anything new or edited since it was read is unchecked.
        job.begin("Checking nothing changed meanwhile")
        var expected = Dictionary(uniqueKeysWithValues: report.files.map { (PathKey($0.path), $0.stamp) })
        let reported = Set(report.problems.map { PathKey($0.path) })
        try Walker.walk(folder, job) { event in
            switch event {
            case .file(let entry):
                if expected.removeValue(forKey: PathKey(entry.path)) != entry.stamp, !reported.contains(PathKey(entry.path)) {
                    problem(entry.path, .changedWhileReading)
                }
            case .problem(let path, let reason, _) where !reported.contains(PathKey(path)):
                problem(path, reason)
            default: break
            }
        }
        for (path, _) in expected { problem(path.string, .changedWhileReading) }

        report.finished = Date()
        return report
    }

    private func findCopy(of file: CheckedFile, notIn folder: String, on drive: Drive, _ here: Set<Identity>,
                          _ places: [Int64: (place: Place, root: String?)], _ job: Job) throws -> CopyStatus {
        var sameDrive: CopyStatus?
        var offline: (place: Place, verified: Date)?
        let candidates = try catalog.files(withHash: file.hash).compactMap { row in
            places[row.place].map { (row, $0.place, $0.root, Drive.isSeparate($0.place.drive, drive)) }
        }
        // Copies on a separate drive first, so that usually only one copy has to be read.
        for (row, place, root, _) in candidates.filter(\.3) + candidates.filter({ !$0.3 }) {
            guard let root else {
                if row.verifiedAt > offline?.verified ?? .distantPast { offline = (place, row.verifiedAt) }
                continue
            }
            if sameDrive != nil, !Drive.isSeparate(place.drive, drive) { continue }
            let path = root + "/" + row.path
            if isInside(path, folder) { continue }
            job.start(row.path)
            let copy: (hash: Data, stamp: FileStamp)
            do {
                copy = try hashFile(at: path, job)
            } catch HoldfastError.cancelled {
                throw HoldfastError.cancelled
            } catch {
                continue // gone or unreadable: not a copy to rely on
            }
            guard copy.hash == file.hash, !here.contains(Identity(copy.stamp)) else { continue }
            // The catalog may predate a drive swap, so judge the drive by where the copy was actually read.
            if let actual = try? driveOf(path), Drive.isSeparate(actual, drive) {
                return .separateDrive(place: place.name, path: path)
            }
            sameDrive = .sameDrive(place: place.name, path: path)
        }
        if let sameDrive { return sameDrive }
        if let offline { return .needsDrive(place: offline.place.name, verified: offline.verified) }
        return .onlyHere
    }

    /// Copies files from a checked folder into a new folder inside `place`, reads each copy back, and updates the report.
    public func rescue(_ report: CheckReport, including wanted: (CopyStatus) -> Bool, to place: Place, _ job: Job) throws -> RescueResult {
        guard let root = root(of: place) else { throw HoldfastError.placeOffline }
        guard !isInside(root, report.folder) else { throw HoldfastError.overlapsPlace(place.name) }
        let indexes = report.files.indices.filter { wanted(report.files[$0].status) }
        let needed = indexes.reduce(Int64(0)) { $0 + report.files[$1].size }
        var fs = statfs()
        guard statfs(root, &fs) == 0 else { throw HoldfastError.io(errno) }
        guard Int64(clamping: fs.f_bavail) * Int64(fs.f_bsize) > needed + 100_000_000 else {
            throw HoldfastError.notEnoughSpace(needed: needed)
        }

        job.begin("Copying to \(place.name)")
        let day = Date().formatted(.iso8601.year().month().day())
        let destination = unusedPath(root + "/Rescued from \(report.name) \(day)")
        let separate = Drive.isSeparate(try driveOf(root), try driveOf(report.folder))
        var result = RescueResult(report: report, folder: destination, copied: 0, failed: [])
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        for index in indexes {
            try job.check()
            let file = report.files[index]
            let target = destination + "/" + file.path
            job.start(file.path)
            do {
                try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                let source = try OpenFile(reading: report.folder + "/" + file.path)
                let stamp = try copyVerified(source, to: target, expected: file.hash, metadataFrom: source, job)
                // Marked as managed until the next scan has looked at where it landed.
                try catalog.record(place: place.id, path: String(target.dropFirst(root == "/" ? 1 : root.count + 1)),
                                   stamp: stamp, hash: file.hash, managed: true, seen: 0)
                result.report.files[index].status = separate
                    ? .separateDrive(place: place.name, path: target) : .sameDrive(place: place.name, path: target)
                result.copied += 1
            } catch HoldfastError.cancelled {
                throw HoldfastError.cancelled
            } catch {
                result.failed.append(file.path)
            }
            job.finishFile()
        }
        return result
    }
}

/// One physical file, whatever path leads to it.
struct Identity: Hashable {
    var device: Int32
    var inode: UInt64
    init(_ stamp: FileStamp) { (device, inode) = (stamp.device, stamp.inode) }
}

/// Swift treats differently encoded accents as equal; a case-sensitive or network disk may not.
struct PathKey: Hashable {
    var string: String
    init(_ string: String) { self.string = string }
    static func == (a: Self, b: Self) -> Bool { a.string.utf8.elementsEqual(b.string.utf8) }
    func hash(into hasher: inout Hasher) { for byte in string.utf8 { hasher.combine(byte) } }
}

/// The path itself, or with " 2", " 3"… before the extension if something is already there.
func unusedPath(_ path: String) -> String {
    var info = stat()
    if lstat(path, &info) != 0 { return path }
    let url = path as NSString
    let suffix = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
    return (2...).lazy.map { "\(url.deletingPathExtension) \($0)\(suffix)" }.first { lstat($0, &info) != 0 }!
}

/// Writes a new file from `source`, then reads it back from the disk. Leaves nothing behind on failure.
func copyVerified(_ source: OpenFile, to path: String, expected: Data, metadataFrom original: OpenFile, _ job: Job) throws -> FileStamp {
    let output = try OpenFile(creating: path)
    do {
        _ = fcntl(output.fd, F_NOCACHE, 1)
        try source.forEachChunk(job) { try output.write($0) }
        return try finish(output, expected: expected, metadataFrom: original, job)
    } catch {
        unlink(path)
        throw error
    }
}

/// Gives a freshly written file its metadata, makes sure it is on the disk, and proves its contents.
func finish(_ output: OpenFile, expected: Data, metadataFrom original: OpenFile, _ job: Job) throws -> FileStamp {
    try copyMetadata(from: original, to: output)
    try output.sync()
    guard try output.hash(job) == expected else { throw HoldfastError.problem(.changedWhileReading) }
    return try FileStamp(fd: output.fd)
}

extension Engine {
    /// Connected places a checked folder's files could be copied to, and whether each is on a separate drive.
    public func destinations(for report: CheckReport) throws -> [(place: Place, separate: Bool)] {
        let source = try driveOf(report.folder)
        return try places().compactMap { place in
            guard let root = root(of: place), !isInside(root, report.folder), access(root, W_OK) == 0 else { return nil }
            return (place, Drive.isSeparate(try driveOf(root), source))
        }
    }
}
