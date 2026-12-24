import CHoldfast
import Foundation
import Testing
@testable import HoldfastCore

private func sh(_ tool: String, _ arguments: [String]) -> (Int32, String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = arguments
    p.standardOutput = pipe
    p.standardError = pipe
    try! p.run()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus, out)
}

@Suite struct ReviewTests {
    // bit rot + the parent folder renamed => rot is recorded as the good contents, recovery data for the good contents deleted.
    @Test func damageSurvivesAFolderRename() throws {
        let f = try Fixture()
        try f.write("DriveA/p/album/photo", randomData(1_000_000))
        let place = try f.add("DriveA/p")
        try f.engine.setKeepsRecoveryData(place, true)
        try f.engine.scan(place, verify: false, Job())
        let good = try #require(try f.engine.catalog.file(place: place.id, path: "album/photo")).hash
        #expect(FileManager.default.fileExists(atPath: f.engine.recoveryURL(good).path))
        try f.damage("DriveA/p/album/photo", at: 70_000, count: 100)
        try FileManager.default.moveItem(atPath: f.path("DriveA/p/album"), toPath: f.path("DriveA/p/Album 2019"))
        let summary = try f.engine.scan(place, verify: true, Job())
        #expect(summary.newlyDamaged == 1, "damage absorbed")
        #expect(try f.engine.damagedFiles().count == 1)
        #expect(FileManager.default.fileExists(atPath: f.engine.recoveryURL(good).path), "recovery data for the good contents was deleted")
    }

    // truncated (size changed) with the date untouched => taken as an edit.
    @Test func truncationWithoutDateChangeIsDamage() throws {
        let f = try Fixture()
        try f.write("DriveA/p/photo", randomData(1_000_000))
        let place = try f.add("DriveA/p")
        var info = stat(); lstat(f.path("DriveA/p/photo"), &info)
        let fd = open(f.path("DriveA/p/photo"), O_RDWR)
        ftruncate(fd, 500_000)
        futimens(fd, [info.st_atimespec, info.st_mtimespec])
        close(fd)
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 1)
    }

    // same, truncated to nothing => looks deleted.
    @Test func emptiedWithoutDateChangeIsDamage() throws {
        let f = try Fixture()
        try f.write("DriveA/p/photo", randomData(100_000))
        let place = try f.add("DriveA/p")
        try f.engine.setKeepsRecoveryData(place, true)
        try f.engine.scan(place, verify: false, Job())
        var info = stat(); lstat(f.path("DriveA/p/photo"), &info)
        let fd = open(f.path("DriveA/p/photo"), O_RDWR)
        ftruncate(fd, 0)
        futimens(fd, [info.st_atimespec, info.st_mtimespec])
        close(fd)
        let s = try f.engine.scan(place, verify: true, Job())
        #expect(s.newlyDamaged == 1)
        #expect(try f.engine.summary(of: place).files == 1)
        #expect(f.engine.recoveryDataSize() > 0)
    }

    // "._x" beside "x" on a disk that stores attributes natively is a file of its own.
    @Test func dotUnderscoreFileIsContents() throws {
        let f = try Fixture()
        try f.write("DriveA/old/x", "contents of x")
        try f.write("DriveA/old/._x", randomData(5000))
        try f.write("DriveB/backup/x", "contents of x")
        try f.add("DriveB/backup")
        let report = try f.engine.check(folder: f.path("DriveA/old"), Job())
        #expect(report.verdict != .safe)
    }

    // place vanishes for a moment mid-scan (flaky cable) and is back before the walk ends.
    @Test func bounceMidScanDoesNotForgetFiles() throws {
        let f = try Fixture()
        for i in 0..<4000 { try f.write("DriveA/p/d/f\(i)", "file \(i)") }
        let place = try f.add("DriveA/p")
        #expect(try f.engine.summary(of: place).files == 4000)
        let job = Job()
        let p = f.path("DriveA/p"), gone = f.path("DriveA/gone")
        let t = Thread {
            while job.snapshot.files < 500 { usleep(100) }
            rename(p, gone)
            while job.snapshot.files < 3000 { usleep(100) }
            rename(gone, p)
        }
        t.start()
        _ = try? f.engine.scan(place, verify: true, job)
        #expect(try f.engine.summary(of: place).files == 4000)
    }

    // share must not leak the keeper's metadata into the other file or drop the other file's.
    @Test func shareKeepsEverything() throws {
        let f = try Fixture()
        let contents = randomData(300_000)
        try f.write("DriveA/p/a", contents)
        try f.write("DriveA/p/b", contents)
        let a = f.path("DriveA/p/a"), b = f.path("DriveA/p/b")
        // keeper-only things
        #expect(sh("/bin/chmod", ["+a", "everyone deny writeextattr", a]).0 == 0)
        setxattr(a, "com.apple.quarantine", "0083;00000000;Safari;", 21, 0, 0)
        setxattr(a, "com.apple.metadata:kMDItemWhereFroms", "x", 1, 0, 0)
        chflags(a, UInt32(UF_HIDDEN))
        // b-only things
        setxattr(b, "com.apple.ResourceFork", "rsrc", 4, 0, 0)
        setxattr(b, "com.apple.FinderInfo", [UInt8](repeating: 7, count: 32), 32, 0, 0)
        #expect(sh("/usr/bin/chgrp", ["everyone", b]).0 == 0)
        chmod(b, 0o604)
        chflags(b, UInt32(UF_NODUMP))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86400)], ofItemAtPath: b)
        let lsBefore = sh("/bin/ls", ["-le@O", b]).1
        var before = stat(); lstat(b, &before)
        _ = try shareStorage(of: a, with: b, Job())
        var after = stat(); lstat(b, &after)
        let lsAfter = sh("/bin/ls", ["-le@O", b]).1
        #expect(after.st_gid == before.st_gid)
        #expect(after.st_mode == before.st_mode)
        #expect(after.st_flags == before.st_flags)
        #expect(after.st_atimespec.tv_sec == before.st_atimespec.tv_sec)
        #expect(after.st_birthtimespec.tv_nsec == before.st_birthtimespec.tv_nsec)
        #expect(lsAfter.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            == lsBefore.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression))
    }

    // b had an ACL, keeper none; and reverse covered above.
    @Test func shareKeepsACL() throws {
        let f = try Fixture()
        let contents = randomData(300_000)
        try f.write("DriveA/p/a", contents)
        try f.write("DriveA/p/b", contents)
        let a = f.path("DriveA/p/a"), b = f.path("DriveA/p/b")
        #expect(sh("/bin/chmod", ["+a", "everyone allow read", b]).0 == 0)
        _ = try shareStorage(of: a, with: b, Job())
        let lsAfter = sh("/bin/ls", ["-le", b]).1
        #expect(lsAfter.contains("allow read"))
    }

    // exFAT / FAT drives: scan, check, rescue, repair.
    @Test(arguments: ["ExFAT", "MS-DOS FAT32", "HFS+"])
    func otherFileSystems(fs: String) throws {
        let f = try Fixture()
        let image = f.path("disk.dmg"), mount = f.path("DriveB")
        try hdiutil(["create", "-size", "400m", "-fs", fs, "-volname", "HFT", image])
        try hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount])
        defer { try? hdiutil(["detach", mount, "-force"]) }
        let contents = randomData(300_000)
        try f.write("DriveA/p/photo.jpg", contents)
        setxattr(f.path("DriveA/p/photo.jpg"), "user.tag", "1", 1, 0, 0)
        try f.write("DriveB/backup/keep.txt", "keep")
        let backup = try f.add("DriveB/backup")
        // rescue onto it
        let report = try f.engine.check(folder: f.path("DriveA/p"), Job())
        #expect(report.verdict == .onlyHere)
        let rescued = try f.engine.rescue(report, including: { $0 == .onlyHere }, to: backup, Job())
        #expect(rescued.failed.isEmpty)
        // repair on it
        try f.write("DriveB/backup/photo.jpg", contents)
        try f.engine.scan(backup, verify: false, Job())
        let p = try f.add("DriveA/p")
        _ = p
        try f.damage("DriveB/backup/photo.jpg", at: 5000, count: 300)
        try f.engine.scan(backup, verify: true, Job())
        if let damaged = try f.engine.damagedFiles().first {
            let before = try f.read("DriveB/backup/photo.jpg")
            let aside = try f.engine.repair(damaged, Job())
            #expect(try f.read("DriveB/backup/photo.jpg") == contents)
            #expect(FileManager.default.contents(atPath: aside) == before, "the damaged original was not kept")
        } else { Issue.record("damage not found on \(fs)") }
        // second scan after remount must not call anything damaged
        try hdiutil(["detach", mount, "-force"])
        try hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount])
        let again = try f.engine.scan(backup, verify: false, Job())
        #expect(again.newlyDamaged == 0)
    }

    // Where swapping works it must be used: it never leaves a moment without a file under the name.
    @Test func swapsNamesOnAPFS() throws {
        let f = try Fixture()
        try f.write("DriveA/a", "a")
        try f.write("DriveA/b", "b")
        #expect(try swapNames(f.path("DriveA/a"), f.path("DriveA/b")))
        #expect(try f.read("DriveA/a") == Data("b".utf8))
        #expect(try f.read("DriveA/b") == Data("a".utf8))
    }

    // The old name is still there, so the second name must not take over its record.
    @Test func newHardLinkDoesNotHideDamage() throws {
        let f = try Fixture()
        try f.write("DriveA/p/z", randomData(50_000))
        let place = try f.add("DriveA/p")
        #expect(link(f.path("DriveA/p/z"), f.path("DriveA/p/a")) == 0)
        try f.damage("DriveA/p/z")
        try f.engine.scan(place, verify: true, Job())
        #expect(try f.engine.damagedFiles().map(\.path) == ["z"])
    }

    @Test func repairLeavesAFileThatWasEditedMeanwhile() throws {
        let f = try Fixture()
        let contents = randomData(50_000)
        try f.write("DriveA/p/x", contents)
        try f.write("DriveB/backup/x", contents)
        let place = try f.add("DriveA/p")
        try f.add("DriveB/backup")
        try f.damage("DriveA/p/x")
        try f.engine.scan(place, verify: true, Job())
        let damaged = try #require(try f.engine.damagedFiles().first)
        try f.write("DriveA/p/x", "edited by hand")
        #expect(throws: HoldfastError.editedSince) { try f.engine.repair(damaged, Job()) }
        #expect(try f.read("DriveA/p/x") == Data("edited by hand".utf8))
    }

    // Installers and package managers give every file they write the same old date.
    @Test func replacedFileWithTheSameDateIsNotDamage() throws {
        let f = try Fixture()
        try f.write("DriveA/p/x", "version 1")
        let date = [FileAttributeKey.modificationDate: Date(timeIntervalSince1970: 499_162_500)]
        try FileManager.default.setAttributes(date, ofItemAtPath: f.path("DriveA/p/x"))
        let place = try f.add("DriveA/p")
        try f.write("DriveA/p/new", "version 2")
        try FileManager.default.setAttributes(date, ofItemAtPath: f.path("DriveA/p/new"))
        #expect(rename(f.path("DriveA/p/new"), f.path("DriveA/p/x")) == 0)
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 0)
        #expect(try f.engine.damagedFiles().isEmpty)
    }

    @Test(arguments: [("//user:pw@NAS.local/Media", "nas.local"), ("//nas:445/a", "nas"), ("nas:/export/a", "nas"),
                      ("//guest:@Living%20Room._smb._tcp.local/x", "living room._smb._tcp.local"), ("//[fe80::1]/x", "fe80::1"), ("macfuse@3", "")])
    func serverNames(source: String, host: String) { #expect(Drive.server(in: source) == host) }

    @Test func sharesOfThisMacAreRecognised() {
        #expect(Drive.isThisMac("localhost"))
        #expect(Drive.isThisMac("127.0.0.1"))
        #expect(Drive.isThisMac(ProcessInfo.processInfo.hostName.lowercased()))
        #expect(!Drive.isThisMac("some-nas.local"))
    }
}
