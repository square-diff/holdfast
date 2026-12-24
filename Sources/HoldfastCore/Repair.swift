import Foundation

public struct DamagedFile: Sendable, Identifiable {
    public var id: Int64
    public var place: Place
    public var path: String
    public var size: Int64
    /// When the contents were last known to be good.
    public var lastGood: Date
    /// Another copy or recovery data is on hand. The attempt itself can still fail.
    public var canRepair: Bool
}

extension Engine {
    public func damagedFiles() throws -> [DamagedFile] {
        let places = Dictionary(uniqueKeysWithValues: try places().map { ($0.id, $0) })
        let online = places.mapValues { isOnline($0) }
        return try catalog.query("SELECT \(Catalog.fileColumns) FROM files f WHERE damaged=1 ORDER BY place,path", [], Catalog.file).compactMap { row in
            guard let place = places[row.place] else { return nil }
            let hasCopy = try catalog.files(withHash: row.hash).contains { online[$0.place] == true }
            let hasRecovery = FileManager.default.fileExists(atPath: recoveryURL(row.hash).path)
            return DamagedFile(id: row.id, place: place, path: row.path, size: row.size, lastGood: row.verifiedAt,
                               canRepair: online[row.place] == true && (hasCopy || hasRecovery))
        }
    }

    /// Restores the original contents. The damaged file stays beside it under a new name, which is returned.
    @discardableResult
    public func repair(_ file: DamagedFile, _ job: Job) throws -> String {
        job.begin("Repairing")
        job.start(file.path)
        guard let root = root(of: file.place) else { throw HoldfastError.placeOffline }
        guard let row = try catalog.file(place: file.place.id, path: file.path), row.damaged else { throw HoldfastError.noGoodCopy }
        let path = root + "/" + file.path
        let damaged = try OpenFile(reading: path)
        let folder = (path as NSString).deletingLastPathComponent
        let temporary = folder + "/.holdfast-" + UUID().uuidString

        try rebuild(row, damaged, at: temporary, job)
        do {
            let name = path as NSString
            let suffix = name.pathExtension.isEmpty ? "" : "." + name.pathExtension
            let aside = unusedPath(name.deletingPathExtension + " (damaged)" + suffix)
            // Exclusive renames: neither step can replace a file.
            guard renamex_np(path, aside, UInt32(RENAME_EXCL)) == 0 else { throw HoldfastError.io(errno) }
            guard renamex_np(temporary, path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                _ = renamex_np(aside, path, UInt32(RENAME_EXCL))
                throw HoldfastError.io(code)
            }
            var info = stat()
            guard lstat(path, &info) == 0 else { throw HoldfastError.io(errno) }
            try catalog.record(place: row.place, path: row.path, stamp: FileStamp(info), hash: row.hash, managed: row.managed, seen: 0)
            return aside
        } catch {
            unlink(temporary)
            throw error
        }
    }

    /// Writes verified original contents to `output`, from another copy if there is one, else from recovery data.
    private func rebuild(_ row: FileRow, _ damaged: OpenFile, at output: String, _ job: Job) throws {
        let places = Dictionary(uniqueKeysWithValues: try places().map { ($0.id, $0) })
        for copy in try catalog.files(withHash: row.hash) {
            guard let place = places[copy.place], let root = root(of: place),
                  let source = try? OpenFile(reading: root + "/" + copy.path) else { continue }
            do {
                _ = try copyVerified(source, to: output, expected: row.hash, metadataFrom: damaged, job)
                return
            } catch HoldfastError.cancelled {
                throw HoldfastError.cancelled
            } catch HoldfastError.io(ENOSPC) {
                throw HoldfastError.notEnoughSpace(needed: row.size)
            } catch {
                continue // that copy is no good either
            }
        }
        let recovery = recoveryURL(row.hash)
        guard FileManager.default.fileExists(atPath: recovery.path) else { throw HoldfastError.noGoodCopy }
        let file = try OpenFile(creating: output)
        do {
            try RecoveryFile.rebuild(from: damaged.fd, using: recovery, expected: row.hash, into: file.fd) { job.isCancelled }
            _ = try finish(file, expected: row.hash, metadataFrom: damaged, job)
        } catch {
            unlink(output)
            switch error {
            case RecoveryError.cancelled: throw HoldfastError.cancelled
            case RecoveryError.io(let code): throw HoldfastError.io(code)
            case is RecoveryError: throw HoldfastError.noGoodCopy
            default: throw error
            }
        }
    }

    /// For a file that was changed on purpose by something that kept its date: takes the current contents as correct.
    public func acceptAsIs(_ file: DamagedFile, _ job: Job) throws {
        guard let root = root(of: file.place) else { throw HoldfastError.placeOffline }
        guard let row = try catalog.file(place: file.place.id, path: file.path) else { return }
        job.begin("Reading")
        let (hash, stamp) = try hashFile(at: root + "/" + file.path, job)
        try catalog.record(place: row.place, path: row.path, stamp: stamp, hash: hash, managed: row.managed, seen: 0)
    }
}
