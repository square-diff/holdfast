import CHoldfast
import CryptoKit
import Foundation
import Testing

@testable import HoldfastCore

private struct RecoveryFixture {
    let directory: URL
    let original: Data
    let hash: Data
    var recovery: URL { directory.appendingPathComponent("file.hfr") }

    init(size: Int) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("hf-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var bytes = Data(count: size)
        bytes.withUnsafeMutableBytes { if let base = $0.baseAddress { arc4random_buf(base, $0.count) } }
        original = bytes
        hash = Data(SHA256.hash(data: bytes))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func descriptor(_ data: Data, _ name: String = "input") throws -> FileHandle {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return try FileHandle(forReadingFrom: url)
    }

    func create(expected: Data? = nil, isCancelled: () -> Bool = { false }) throws {
        let input = try descriptor(original)
        try RecoveryFile.create(for: input.fileDescriptor, expected: expected ?? hash, at: recovery, isCancelled: isCancelled)
    }

    func rebuild(_ damaged: Data, expected: Data? = nil) throws -> Data {
        let input = try descriptor(damaged)
        let url = directory.appendingPathComponent("output")
        try Data().write(to: url)
        let output = try FileHandle(forWritingTo: url)
        try RecoveryFile.rebuild(from: input.fileDescriptor, using: recovery, expected: expected ?? hash,
                                 into: output.fileDescriptor, isCancelled: { false })
        return try Data(contentsOf: url)
    }

    func isIntact(expected: Data? = nil) throws -> Bool {
        try RecoveryFile.isIntact(at: recovery, expected: expected ?? hash, isCancelled: { false })
    }

    var leftovers: [String] {
        get throws {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0 != "input" && $0 != "output" }
        }
    }
}

private func flip(_ data: inout Data, at offset: Int) { data[offset] ^= 0x5A }

@Test(arguments: [0, 1, 4095, 4096, 4097, 1_000_003, (64 << 20) + 12_345])
func recoveryRoundTrip(size: Int) throws {
    let f = try RecoveryFixture(size: size)
    defer { f.remove() }
    try f.create()
    #expect(try f.isIntact())
    #expect(try f.leftovers == ["file.hfr"])
    let mode = try FileManager.default.attributesOfItem(atPath: f.recovery.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    #expect(try f.rebuild(f.original) == f.original)
    var damaged = f.original
    if size > 0 {
        flip(&damaged, at: 0)
        flip(&damaged, at: size - 1) // in the second segment for the largest size
    }
    // Two blocks may be more than a one-parity segment can take.
    if size <= 4096 || size > 1_000_000 { #expect(try f.rebuild(damaged) == f.original) }
}

// 1,000,003 bytes: blockSize 16384, k = 62, m = 7.
@Test func recoveryUpToTheLimitAndBeyond() throws {
    let f = try RecoveryFixture(size: 1_000_003)
    defer { f.remove() }
    try f.create()
    let good = try Data(contentsOf: f.recovery)
    let blockSize = 16384, k = 62, m = 7
    let parityStart = good.count - m * blockSize

    for _ in 0..<20 {
        let lost = Array((0..<(k + m)).shuffled().prefix(m))
        var damaged = f.original
        var recovery = good
        for block in lost {
            if block < k {
                flip(&damaged, at: block * blockSize + Int.random(in: 0..<min(blockSize, f.original.count - block * blockSize)))
            } else {
                flip(&recovery, at: parityStart + (block - k) * blockSize + Int.random(in: 0..<blockSize))
            }
        }
        try recovery.write(to: f.recovery)
        #expect(try f.isIntact() == lost.allSatisfy { $0 < k })
        #expect(try f.rebuild(damaged) == f.original)
    }

    try good.write(to: f.recovery)
    var damaged = f.original
    for block in (0..<k).shuffled().prefix(m + 1) { flip(&damaged, at: block * blockSize) }
    #expect(throws: RecoveryError.tooDamaged) { try f.rebuild(damaged) }

    // Truncated and extended input: the last 7 blocks start at 55 * blockSize.
    #expect(try f.rebuild(f.original.prefix(55 * blockSize)) == f.original)
    #expect(throws: RecoveryError.tooDamaged) { try f.rebuild(f.original.prefix(55 * blockSize - 1)) }
    #expect(try f.rebuild(f.original + Data(repeating: 7, count: 100_000)) == f.original)
}

@Test func recoveryOfEntirelyLostSmallFile() throws {
    let f = try RecoveryFixture(size: 4096)
    defer { f.remove() }
    try f.create()
    #expect(try f.rebuild(Data()) == f.original)

    // A descriptor whose reads fail: every block is an erasure, not a crash or an early exit.
    let url = f.directory.appendingPathComponent("output")
    let unreadable = try FileHandle(forWritingTo: url)
    try unreadable.truncate(atOffset: 0)
    let output = try FileHandle(forWritingTo: f.directory.appendingPathComponent("input"))
    try output.truncate(atOffset: 0)
    try RecoveryFile.rebuild(from: unreadable.fileDescriptor, using: f.recovery, expected: f.hash,
                             into: output.fileDescriptor, isCancelled: { false })
    #expect(try Data(contentsOf: f.directory.appendingPathComponent("input")) == f.original)
}

@Test func recoveryRefusesWrongContent() throws {
    let f = try RecoveryFixture(size: 100_000)
    defer { f.remove() }
    let wrong = Data(repeating: 1, count: 32)
    #expect(throws: RecoveryError.contentMismatch) { try f.create(expected: wrong) }
    #expect(try f.leftovers.isEmpty)
    #expect(throws: RecoveryError.cancelled) { try f.create(isCancelled: { true }) }
    #expect(try f.leftovers.isEmpty)
    try f.create()
    #expect(try !f.isIntact(expected: wrong))
    #expect(throws: RecoveryError.contentMismatch) { try f.rebuild(f.original, expected: wrong) }
    #expect(throws: RecoveryError.cancelled) {
        try RecoveryFile.isIntact(at: f.recovery, expected: f.hash, isCancelled: { true })
    }
}

@Test func recoveryFileFuzz() throws {
    let f = try RecoveryFixture(size: 50_000)
    defer { f.remove() }
    try f.create()
    let good = try Data(contentsOf: f.recovery)
    var damaged = f.original
    flip(&damaged, at: 20_000)

    for round in 0..<400 {
        var bad = good
        switch round % 4 {
        case 0: bad = good.prefix(Int.random(in: 0..<good.count))
        case 1: for _ in 0..<Int.random(in: 1...8) { bad[Int.random(in: 0..<bad.count)] ^= UInt8.random(in: 1...255) }
        case 2: // header fields, including absurd sizes
            let at = Int.random(in: 0..<52)
            for i in at..<min(at + 8, 52) { bad[i] = round % 8 == 2 ? 0xFF : UInt8.random(in: 0...255) }
        default: bad = Data((0..<Int.random(in: 0..<300)).map { _ in UInt8.random(in: 0...255) })
        }
        try bad.write(to: f.recovery)
        if bad != good { #expect(try !f.isIntact()) }
        do {
            #expect(try f.rebuild(damaged) == f.original)
        } catch is RecoveryError {}
    }

    // A forged size with a matching checksum must still be rejected before anything is allocated.
    for size in [UInt64.max, 1 << 61, 1 << 40, 50_000_000] {
        var forged = Data(good.prefix(52))
        withUnsafeBytes(of: size.littleEndian) { forged.replaceSubrange(12..<20, with: $0) }
        forged += Data(SHA256.hash(data: forged))
        try forged.write(to: f.recovery)
        #expect(throws: RecoveryError.damagedRecoveryFile) { try f.rebuild(damaged) }
    }
}

@Test func galoisKernelMatchesBitwiseMultiply() {
    func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var product = 0
        for bit in 0..<8 where b >> bit & 1 == 1 { product ^= Int(a) << bit }
        for bit in (8..<15).reversed() where product >> bit & 1 == 1 { product ^= 0x11D << (bit - 8) }
        return UInt8(product)
    }
    let source = (0..<300).map { UInt8($0 & 255) }
    for c in 0...255 {
        let coefficient = UInt8(c)
        if c > 0 { #expect(multiply(coefficient, hf_gf_inv(coefficient)) == 1) }
        for length in [0, 1, 15, 16, 17, 299] {
            var target = (0..<300).map { UInt8(($0 * 7) & 255) }
            var expected = target
            for i in 0..<length { expected[i + 1] ^= multiply(coefficient, source[i]) }
            target.withUnsafeMutableBufferPointer { t in
                source.withUnsafeBufferPointer { s in
                    hf_gf_muladd(t.baseAddress! + 1, s.baseAddress!, coefficient, length) // unaligned destination
                }
            }
            #expect(target == expected)
        }
    }
}
