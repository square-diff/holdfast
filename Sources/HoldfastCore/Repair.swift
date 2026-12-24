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
        guard row.isUnedited(FileStamp(damaged.info), onFAT: isFAT(root)) else { throw HoldfastError.editedSince }
        let folder = (path as NSString).deletingLastPathComponent
        let temporary = folder + "/.holdfast-" + UUID().uuidString

        try rebuild(row, damaged, at: temporary, job)
        var repaired = stat()
        guard lstat(temporary, &repaired) == 0 else { throw HoldfastError.io(errno) }
        do {
            let name = path as NSString
            let suffix = name.pathExtension.isEmpty ? "" : "." + name.pathExtension
            let aside = unusedPath(name.deletingPathExtension + " (damaged)" + suffix)
            var info = stat()
            // Repairing can take a while. If the file was edited or replaced meanwhile, leave it alone.
            guard lstat(path, &info) == 0, FileStamp(info) == FileStamp(damaged.info) else {
                throw HoldfastError.editedSince
            }
            if renamex_np(temporary, path, UInt32(RENAME_SWAP)) == 0 {
                // The name never stops pointing at a file, even if the power goes now.
                try renameExclusively(temporary, to: aside)
            } else {
                guard errno == ENOTSUP else { throw HoldfastError.io(errno) }
                try renameExclusively(path, to: aside)
                do { try renameExclusively(temporary, to: path) } catch {
                    try? renameExclusively(aside, to: path)
                    throw error
                }
            }
            guard lstat(path, &info) == 0 else { throw HoldfastError.io(errno) }
            try catalog.record(place: row.place, path: row.path, stamp: FileStamp(info), hash: row.hash, managed: row.managed, seen: 0)
            return aside
        } catch {
            // After a swap this name holds the damaged original, which is never removed.
            var info = stat()
            if lstat(temporary, &info) == 0, info.st_ino == repaired.st_ino { unlink(temporary) }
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
