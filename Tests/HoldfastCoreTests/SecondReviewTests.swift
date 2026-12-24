import CHoldfast
import Foundation
import Testing
@testable import HoldfastCore

private func run(_ tool: String, _ arguments: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = arguments
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit(); return p.terminationStatus
}
private func setDate(_ path: String, _ seconds: Int) {
    var t = [timespec(tv_sec: seconds, tv_nsec: 0), timespec(tv_sec: seconds, tv_nsec: 0)]
    utimensat(AT_FDCWD, path, &t, 0)
}

@Suite struct SecondReviewTests {
    // renaming only the case of a name leaves the old row behind for ever.
    @Test func caseOnlyRenameLeavesNoStaleRow() throws {
        let f = try Fixture()
        try f.write("DriveA/p/photo.jpg", randomData(50_000))
        let place = try f.add("DriveA/p")
        #expect(rename(f.path("DriveA/p/photo.jpg"), f.path("DriveA/p/Photo.JPG")) == 0)
        try f.engine.scan(place, verify: false, Job())
        #expect(try f.engine.summary(of: place).files == 1)
        // and once the file is really edited, the stale row still claims the old contents are here
        try f.write("DriveA/p/Photo.JPG", randomData(60_000), age: 10)
        try f.engine.scan(place, verify: true, Job())
        try f.engine.scan(place, verify: true, Job())
        #expect(try f.engine.summary(of: place).files == 1)
    }

    // damage + a case-only rename of the folder.
    @Test func damageSurvivesACaseOnlyFolderRename() throws {
        let f = try Fixture()
        try f.write("DriveA/p/album/photo", randomData(100_000))
        let place = try f.add("DriveA/p")
        try f.damage("DriveA/p/album/photo", at: 500, count: 10)
        #expect(rename(f.path("DriveA/p/album"), f.path("DriveA/p/Album")) == 0)
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 1)
    }

    // a folder moved elsewhere and replaced by a link: its rows stay, claiming the contents are still in this place.
    @Test func folderReplacedByLinkIsForgotten() throws {
        let f = try Fixture()
        try f.write("DriveA/p/docs/a", randomData(50_000))
        try f.write("DriveA/p/keep", "keep")
        let place = try f.add("DriveA/p")
        try FileManager.default.createDirectory(atPath: f.path("DriveA/elsewhere"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: f.path("DriveA/p/docs"), toPath: f.path("DriveA/elsewhere/docs"))
        symlink(f.path("DriveA/elsewhere/docs"), f.path("DriveA/p/docs"))
        try f.engine.scan(place, verify: true, Job())
        #expect(try f.engine.summary(of: place).files == 1)
    }

    // exFAT and FAT.
    @Test(arguments: ["ExFAT", "MS-DOS FAT32"])
    func madeUpInodes(fs: String) throws {
        let f = try Fixture()
        let image = f.path("disk.dmg"), mount = f.path("DriveB")
        #expect(run("/usr/bin/hdiutil", ["create", "-size", "40m", "-fs", fs, "-volname", "HFT", image]) == 0)
        #expect(run("/usr/bin/hdiutil", ["attach", image, "-nobrowse", "-mountpoint", mount]) == 0)
        defer { _ = run("/usr/bin/hdiutil", ["detach", mount, "-force"]) }
        func remount() {
            #expect(run("/usr/bin/hdiutil", ["detach", mount, "-force"]) == 0)
            #expect(run("/usr/bin/hdiutil", ["attach", image, "-nobrowse", "-mountpoint", mount]) == 0)
        }
        let date = 1_700_000_000

        // one file deleted, a different one with the same date takes its place under another name.
        try f.write("DriveB/p/keep", "keep")
        try f.write("DriveB/p/old-report.pdf", randomData(30_000)); setDate(f.path("DriveB/p/old-report.pdf"), date)
        let place = try f.add("DriveB/p")
        unlink(f.path("DriveB/p/old-report.pdf"))
        try f.write("DriveB/p/new-report.pdf", randomData(31_000)); setDate(f.path("DriveB/p/new-report.pdf"), date)
        let replaced = try f.engine.scan(place, verify: true, Job())
        #expect(replaced.newlyDamaged == 0, "a new file was called damaged because it reused a made-up inode")

        // same across a remount (delete + create happen while Holdfast is not looking)
        for row in try f.engine.damagedFiles() { try f.engine.acceptAsIs(row, Job()) }
        try f.engine.scan(place, verify: true, Job())
        for i in 0..<5 { try f.write("DriveB/p/set/a\(i)", randomData(20_000 + i)); setDate(f.path("DriveB/p/set/a\(i)"), date) }
        try f.engine.scan(place, verify: true, Job())
        try FileManager.default.removeItem(atPath: f.path("DriveB/p/set"))
        for i in 0..<5 { try f.write("DriveB/p/other/b\(i)", randomData(25_000 + i)); setDate(f.path("DriveB/p/other/b\(i)"), date) }
        remount()
        let moved = try f.engine.scan(place, verify: true, Job())
        #expect(moved.newlyDamaged == 0)

        // real damage, then a remount: still found?
        try f.write("DriveB/p/photo", randomData(100_000))
        try f.engine.scan(place, verify: true, Job())
        try f.damage("DriveB/p/photo", at: 100, count: 10)
        remount()
        #expect(try f.engine.scan(place, verify: true, Job()).newlyDamaged == 1, "damage missed after a remount")
    }
}
