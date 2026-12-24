import CHoldfast
import Foundation
import Testing
@testable import HoldfastCore

/// A mounted disk image with a file system of its own. Call `detach` when done.
final class DiskImage {
    private let image: String, mount: String
    private var device = ""

    init(_ fs: String, size: String, at mount: String) throws {
        image = mount + ".dmg"
        self.mount = mount
        try hdiutil(["create", "-ov", "-size", size, "-fs", fs, "-volname", "HFT", image])
        try attach()
    }

    func attach() throws {
        let output = try hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount])
        device = try #require(output.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("/dev/disk") }.map(String.init))
    }

    /// By device: a busy image can lose its mount point first, and could then not be found by it.
    func detach() throws { try hdiutil(["detach", device, "-force"]) { access(self.device, F_OK) != 0 } }

    /// The test groups run as separate processes, and macOS can refuse disk images while it is busy with others.
    /// So these take turns, and try again for a while.
    @discardableResult
    private func hdiutil(_ arguments: [String], isDone: () -> Bool = { false }) throws -> String {
        let lock = open(NSTemporaryDirectory() + "holdfast-tests-hdiutil.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX) == 0)
        var output = ""
        for attempt in 0..<6 {
            if attempt > 0 { sleep(2) }
            if isDone() { return output }
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = arguments
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            if p.terminationStatus == 0 { return output }
        }
        try #require(Bool(false), "hdiutil \(arguments[0]) kept failing: \(output)")
        return output
    }
}

/// Folders under a temporary directory. A path containing "/DriveB/" counts as a separate physical drive.
final class Fixture {
    let base: String
    let engine: Engine
    let offline = Offline()

    final class Offline: @unchecked Sendable { var names: Set<String> = [] }

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("holdfast-" + UUID().uuidString)
        for folder in ["DriveA", "DriveB", "Store"] {
            try FileManager.default.createDirectory(at: url.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        base = try canonicalPath(url.path)
        let offline = offline
        engine = try Engine(storage: url.appendingPathComponent("Store"),
                            locate: { offline.names.contains($0.name) ? nil : $0.path },
                            driveOf: { path in
            _ = try canonicalPath(path)
            let name = path.contains("/DriveB") ? "B" : "A"
            return Drive(volume: name, key: name, provable: true)
        })
    }

    deinit { try? FileManager.default.removeItem(atPath: base) }

    func path(_ relative: String) -> String { base + "/" + relative }

    func write(_ relative: String, _ contents: Data, age: TimeInterval = 86400) throws {
        let url = URL(fileURLWithPath: path(relative))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
    }

    func write(_ relative: String, _ text: String) throws { try write(relative, Data(text.utf8)) }

    /// Changes bytes the way a failing disk does: without touching the modification date.
    func damage(_ relative: String, at offset: off_t = 0, count: Int = 1) throws {
        var info = stat()
        lstat(path(relative), &info)
        let fd = open(path(relative), O_RDWR)
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: count)
        pread(fd, &bytes, count, offset)
        bytes = bytes.map { ~$0 }
        #expect(pwrite(fd, bytes, count, offset) == count)
        let times = [info.st_atimespec, info.st_mtimespec]
        futimens(fd, times)
    }

    func read(_ relative: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path(relative))) }

    @discardableResult
    func add(_ relative: String) throws -> Place {
        let place = try engine.addPlace(path: path(relative), bookmark: Data())
        try engine.scan(place, verify: false, Job())
        return try reload(place)
    }

    func reload(_ place: Place) throws -> Place { try engine.places().first { $0.id == place.id }! }
}

func randomData(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
    return data
}

@Suite struct ScanTests {
    @Test func countsAndForgetsDeletedFiles() throws {
        let f = try Fixture()
        try f.write("DriveA/p/one.txt", "one")
        try f.write("DriveA/p/sub/two.txt", "two")
        try f.write("DriveA/p/empty", "")
        let place = try f.add("DriveA/p")
        #expect(try f.engine.summary(of: place).files == 2)
        #expect(try f.engine.summary(of: place).single == 2)
        try FileManager.default.removeItem(atPath: f.path("DriveA/p/one.txt"))
        #expect(try f.engine.scan(place, verify: false, Job()).unchanged == 1)
        #expect(try f.engine.summary(of: place).files == 1)
    }

    @Test func overlappingPlacesAreRefused() throws {
        let f = try Fixture()
        try f.write("DriveA/p/sub/x", "x")
        try f.write("DriveA/pq/x", "x")
        try f.add("DriveA/p")
        #expect(throws: HoldfastError.self) { try f.add("DriveA/p/sub") }
        #expect(throws: HoldfastError.self) { try f.add("DriveA/p") }
        #expect(throws: HoldfastError.self) { try f.add("DriveA") }
        try symlink(f.path("DriveA/p"), to: f.path("DriveA/alias"))
        #expect(throws: HoldfastError.self) { try f.add("DriveA/alias") }
        try f.add("DriveA/pq")
    }

    private func symlink(_ target: String, to link: String) throws {
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    }

    @Test func disconnectedPlaceKeepsItsFiles() throws {
        let f = try Fixture()
        try f.write("DriveB/p/one.txt", "one")
        let place = try f.add("DriveB/p")
        try FileManager.default.moveItem(atPath: f.path("DriveB"), toPath: f.path("gone"))
        #expect(throws: HoldfastError.placeOffline) { try f.engine.scan(place, verify: true, Job()) }
        #expect(try f.engine.summary(of: place).files == 1)
    }

    @Test func unreadableFolderKeepsItsFiles() throws {
        let f = try Fixture()
        try f.write("DriveA/p/locked/one.txt", "one")
        try f.write("DriveA/p/locked2/two.txt", "two")
        let place = try f.add("DriveA/p")
        chmod(f.path("DriveA/p/locked"), 0)
        defer { chmod(f.path("DriveA/p/locked"), 0o755) }
        try FileManager.default.removeItem(atPath: f.path("DriveA/p/locked2"))
        #expect(try f.engine.scan(place, verify: false, Job()).problems == 1)
        #expect(try f.engine.problems(in: place).first?.reason == .noPermission)
        #expect(try f.engine.summary(of: place).files == 1)
    }

    @Test func damageIsFoundByVerifyButEditsAreNot() throws {
        let f = try Fixture()
        try f.write("DriveA/p/photo", "original contents")
        try f.write("DriveA/p/note", "first draft")
        let place = try f.add("DriveA/p")
        try f.damage("DriveA/p/photo")
        try f.write("DriveA/p/note", Data("second draft".utf8), age: 10)
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 1)
        #expect(try f.engine.damagedFiles().map(\.path) == ["photo"])
        #expect(try f.engine.damagedFiles().first?.canRepair == false)
        // Scanning again neither forgets nor recounts it.
        #expect(try f.engine.scan(place, verify: false, Job()).newlyDamaged == 0)
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 0)
        #expect(try f.engine.damagedFiles().count == 1)
        try f.engine.acceptAsIs(try f.engine.damagedFiles()[0], Job())
        #expect(try f.engine.damagedFiles().isEmpty)
    }

    @Test func cancelledScanDeletesNothing() throws {
        let f = try Fixture()
        try f.write("DriveA/p/one", "one")
        let place = try f.add("DriveA/p")
        let job = Job()
        job.cancel()
        #expect(throws: HoldfastError.cancelled) { try f.engine.scan(place, verify: true, job) }
        #expect(try f.engine.summary(of: place).files == 1)
    }

    @Test func checksumListPassesShasum() throws {
        let f = try Fixture()
        try f.write("DriveA/p/plain.txt", "one")
        try f.write("DriveA/p/new\nline \\ slash", "two")
        let place = try f.add("DriveA/p")
        try f.engine.checksumList(for: place).write(toFile: f.path("sums"), atomically: true, encoding: .utf8)
        let shasum = Process()
        shasum.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        shasum.arguments = ["-a", "256", "-c", f.path("sums")]
        shasum.currentDirectoryURL = URL(fileURLWithPath: f.path("DriveA/p"))
        shasum.standardOutput = FileHandle.nullDevice
        try shasum.run()
        shasum.waitUntilExit()
        #expect(shasum.terminationStatus == 0)
    }
}

@Suite struct CheckTests {
    @Test func verdicts() throws {
        let f = try Fixture()
        try f.write("DriveA/old/a", "alpha")
        try f.write("DriveA/old/deep/b", "beta")
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .onlyHere)

        try f.write("DriveA/same/a", "alpha")
        try f.write("DriveA/same/b", "beta")
        try f.add("DriveA/same")
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .sameDrive)

        try f.write("DriveB/backup/x/a", "alpha")
        try f.write("DriveB/backup/x/b", "beta")
        let backup = try f.add("DriveB/backup")
        let report = try f.engine.check(folder: f.path("DriveA/old"), Job())
        #expect(report.verdict == .safe)
        #expect(report.files.count == 2)

        try f.engine.removePlace(try #require(try f.engine.places().first { $0.name == "same" }))
        f.offline.names = [backup.name]
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .needsDrive)
    }

    @Test func emptyFolderIsNotCalledSafe() throws {
        let f = try Fixture()
        try FileManager.default.createDirectory(atPath: f.path("DriveA/old"), withIntermediateDirectories: true)
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .nothingToCheck)
    }

    @Test func copiesInsideTheFolderDoNotCount() throws {
        let f = try Fixture()
        try f.write("DriveA/p/old/a", "alpha")
        try f.write("DriveA/p/old/a2", "alpha")
        try f.add("DriveA/p")
        #expect(try f.engine.check(folder: f.path("DriveA/p/old"), Job()).verdict == .onlyHere)
        #expect(try f.engine.check(folder: f.path("DriveA"), Job()).verdict == .onlyHere)
    }

    @Test func hardLinkIsNotACopy() throws {
        let f = try Fixture()
        try f.write("DriveA/old/a", "alpha")
        try FileManager.default.createDirectory(atPath: f.path("DriveA/p"), withIntermediateDirectories: true)
        #expect(link(f.path("DriveA/old/a"), f.path("DriveA/p/a")) == 0)
        try f.add("DriveA/p")
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .onlyHere)
    }

    @Test func staleCatalogIsNotTrusted() throws {
        let f = try Fixture()
        try f.write("DriveA/old/a", "alpha")
        try f.write("DriveA/old/b", "beta")
        try f.write("DriveB/backup/a", "alpha")
        try f.write("DriveB/backup/b", "beta")
        try f.add("DriveB/backup")
        try f.damage("DriveB/backup/a")
        try FileManager.default.removeItem(atPath: f.path("DriveB/backup/b"))
        let report = try f.engine.check(folder: f.path("DriveA/old"), Job())
        #expect(report.files.allSatisfy { $0.status == .onlyHere })
    }

    @Test func whatCannotBeReadPreventsSafe() throws {
        let f = try Fixture()
        for drive in ["DriveA/old", "DriveB/backup"] {
            try f.write(drive + "/a", "alpha")
            try f.write(drive + "/b", "beta")
        }
        try f.add("DriveB/backup")
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .safe)
        chmod(f.path("DriveA/old/b"), 0)
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .unreadable)
        chmod(f.path("DriveA/old/b"), 0o644)
        #expect(setxattr(f.path("DriveA/old/b"), XATTR_RESOURCEFORK_NAME, "font", 4, 0, 0) == 0)
        let report = try f.engine.check(folder: f.path("DriveA/old"), Job())
        #expect(report.verdict == .unreadable)
        #expect(report.problems.map(\.reason) == [.resourceFork])
    }

    @Test func rescueMakesAFolderSafe() throws {
        let f = try Fixture()
        try f.write("DriveA/old/a", "alpha")
        try f.write("DriveA/old/deep/only.bin", randomData(3_000_000))
        try f.write("DriveB/backup/a", "alpha")
        let backup = try f.add("DriveB/backup")
        let report = try f.engine.check(folder: f.path("DriveA/old"), Job())
        #expect(report.verdict == .onlyHere)
        let result = try f.engine.rescue(report, including: { $0 == .onlyHere }, to: backup, Job())
        #expect(result.copied == 1)
        #expect(result.failed.isEmpty)
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .safe)
        #expect(FileManager.default.contentsEqual(atPath: f.path("DriveA/old/deep/only.bin"), andPath: result.folder + "/deep/only.bin"))
        // A second rescue never writes into the first one's folder.
        let again = try f.engine.rescue(report, including: { $0 == .onlyHere }, to: backup, Job())
        #expect(again.folder != result.folder)
    }

    @Test func rescueReportsFilesThatChangedSinceTheCheck() throws {
        let f = try Fixture()
        try f.write("DriveA/old/a", "alpha")
        try f.write("DriveB/backup/x", "x")
        let backup = try f.add("DriveB/backup")
        let report = try f.engine.check(folder: f.path("DriveA/old"), Job())
        try f.write("DriveA/old/a", "ALPHA")
        let result = try f.engine.rescue(report, including: { $0 == .onlyHere }, to: backup, Job())
        #expect(result.failed == ["a"])
        #expect(try f.engine.check(folder: f.path("DriveA/old"), Job()).verdict == .onlyHere)
        #expect(!FileManager.default.fileExists(atPath: result.folder + "/a"))
    }
}

@Suite struct RepairTests {
    @Test func repairsFromAnotherCopy() throws {
        let f = try Fixture()
        let contents = randomData(200_000)
        try f.write("DriveA/p/photo.jpg", contents)
        try f.write("DriveB/backup/photo.jpg", contents)
        let place = try f.add("DriveA/p")
        try f.add("DriveB/backup")
        try f.damage("DriveA/p/photo.jpg", at: 5000, count: 300)
        let broken = try f.read("DriveA/p/photo.jpg")
        try f.engine.scan(place, verify: true, Job())
        let damaged = try #require(try f.engine.damagedFiles().first)
        #expect(damaged.canRepair)
        let aside = try f.engine.repair(damaged, Job())
        #expect(try f.read("DriveA/p/photo.jpg") == contents)
        #expect(aside.hasSuffix("photo (damaged).jpg"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: aside)) == broken)
        #expect(try f.engine.damagedFiles().isEmpty)
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 0)
    }

    @Test func repairsFromRecoveryDataAlone() throws {
        let f = try Fixture()
        let contents = randomData(1_000_000)
        try f.write("DriveA/p/photo", contents)
        let place = try f.add("DriveA/p")
        try f.engine.setKeepsRecoveryData(place, true)
        try f.engine.scan(place, verify: false, Job())
        #expect(f.engine.recoveryDataSize() > 90_000)
        try f.damage("DriveA/p/photo", at: 70_000, count: 20_000)
        try f.engine.scan(place, verify: true, Job())
        try f.engine.repair(try #require(try f.engine.damagedFiles().first), Job())
        #expect(try f.read("DriveA/p/photo") == contents)
    }

    @Test func hopelessDamageLeavesTheFileAlone() throws {
        let f = try Fixture()
        try f.write("DriveA/p/photo", randomData(1_000_000))
        let place = try f.add("DriveA/p")
        try f.engine.setKeepsRecoveryData(place, true)
        try f.engine.scan(place, verify: false, Job())
        try f.damage("DriveA/p/photo", at: 0, count: 500_000)
        let broken = try f.read("DriveA/p/photo")
        try f.engine.scan(place, verify: true, Job())
        let damaged = try #require(try f.engine.damagedFiles().first)
        #expect(throws: HoldfastError.noGoodCopy) { try f.engine.repair(damaged, Job()) }
        #expect(try f.read("DriveA/p/photo") == broken)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.path("DriveA/p")) == ["photo"])
    }

    @Test func recoveryDataFollowsTheFiles() throws {
        let f = try Fixture()
        try f.write("DriveA/p/photo", randomData(100_000))
        let place = try f.add("DriveA/p")
        try f.engine.setKeepsRecoveryData(place, true)
        try f.engine.scan(place, verify: false, Job())
        #expect(f.engine.recoveryDataSize() > 0)
        try FileManager.default.removeItem(atPath: f.path("DriveA/p/photo"))
        try f.engine.scan(place, verify: false, Job())
        #expect(f.engine.recoveryDataSize() == 0)
    }
}

@Suite struct ShareTests {
    @Test func sharingFreesSpaceAndKeepsEachFilesIdentity() throws {
        let f = try Fixture()
        let contents = randomData(4_000_000)
        try f.write("DriveA/p/a.bin", contents, age: 90_000)
        try f.write("DriveA/p/sub/b.bin", contents, age: 50_000)
        let b = f.path("DriveA/p/sub/b.bin")
        setxattr(f.path("DriveA/p/a.bin"), "only.on.a", "1", 1, 0, 0)
        setxattr(b, "only.on.b", "2", 1, 0, 0)
        chmod(b, 0o640)
        var before = stat(); lstat(b, &before)
        try f.add("DriveA/p")
        let groups = try f.engine.duplicates(Job())
        #expect(groups.count == 1)
        #expect(groups[0].reclaimable >= 4_000_000)
        // Make sure b is the one replaced.
        let stamp = try shareStorage(of: f.path("DriveA/p/a.bin"), with: b, Job())
        var after = stat(); lstat(b, &after)
        #expect(stamp.inode == after.st_ino)
        #expect(after.st_ino != before.st_ino)
        #expect(after.st_mode == before.st_mode)
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
        #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
        #expect(after.st_birthtimespec.tv_sec == before.st_birthtimespec.tv_sec)
        #expect(getxattr(b, "only.on.b", nil, 0, 0, 0) == 1)
        #expect(getxattr(b, "only.on.a", nil, 0, 0, 0) == -1)
        #expect(try f.read("DriveA/p/sub/b.bin") == contents)
        #expect(hf_private_size(b) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.path("DriveA/p/sub")) == ["b.bin"])
    }

    @Test func sharedFilesAreNotOfferedAgainOrCalledDamaged() throws {
        let f = try Fixture()
        let contents = randomData(1_000_000)
        for name in ["a", "b", "c"] { try f.write("DriveA/p/" + name, contents) }
        let place = try f.add("DriveA/p")
        let result = try f.engine.share(try f.engine.duplicates(Job()), Job())
        #expect(result.shared == 2)
        #expect(result.skipped.isEmpty)
        #expect(try f.engine.duplicates(Job()).isEmpty)
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 0)
        for name in ["a", "b", "c"] { #expect(try f.read("DriveA/p/" + name) == contents) }
    }

    @Test func refusals() throws {
        let f = try Fixture()
        try f.write("DriveA/p/a", "same size 1")
        try f.write("DriveA/p/b", "same size 2")
        try f.write("DriveA/p/new", Data("same size 1".utf8), age: 5)
        try f.write("DriveA/p/tool", "same size 1")
        chmod(f.path("DriveA/p/tool"), 0o755)
        link(f.path("DriveA/p/a"), f.path("DriveA/p/linked"))
        for other in ["b", "new", "tool", "linked"] {
            #expect(throws: HoldfastError.self) { try shareStorage(of: f.path("DriveA/p/a"), with: f.path("DriveA/p/" + other), Job()) }
        }
        #expect(try f.read("DriveA/p/b") == Data("same size 2".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.path("DriveA/p")).count == 5)
    }

    @Test func filesOwnedByAppsAreNotOffered() throws {
        let f = try Fixture()
        let contents = randomData(500_000)
        try f.write("DriveA/p/a", contents)
        try f.write("DriveA/p/.git/b", contents)
        try f.write("DriveA/p/Thing.app/Contents/c", contents)
        try f.write("DriveA/p/Library/d", contents)
        try f.write("DriveA/p/installer.dmg", contents)
        try f.write("DriveA/p/installer.pkg", contents)
        try f.write("DriveA/p/run.command", contents)
        try f.add("DriveA/p")
        #expect(try f.engine.duplicates(Job()).isEmpty)
    }
}

@Suite struct DriveTests {
    @Test func startupDiskIsRecognised() throws {
        let drive = try Drive(containing: NSHomeDirectory())
        #expect(drive.key == "internal")
        #expect(drive.provable)
    }

    @Test func diskImageIsNeverASeparateDrive() throws {
        let f = try Fixture()
        let mount = f.path("mount")
        let disk = try DiskImage("APFS", size: "20m", at: mount)
        defer { try? disk.detach() }
        let drive = try Drive(containing: mount)
        #expect(!drive.provable)
        #expect(!Drive.isSeparate(drive, try Drive(containing: NSHomeDirectory())))
        // A walk does not wander onto another disk, and says so.
        var problems: [FileProblem] = []
        try Walker.walk(f.base, Job()) { if case .problem(_, let reason, _) = $0 { problems.append(reason) } }
        #expect(problems == [.otherDisk])
    }
}
