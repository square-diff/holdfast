import CHoldfast
import CryptoKit
import Foundation

// Recovery file, all integers little-endian:
//   "HFRECOV\0", u32 version = 1, u64 original size, SHA-256 of the original
//   per 64 MiB segment: SHA-256 of each data block (zero padded), then of each parity block
//   SHA-256 of everything above
//   the parity blocks, segment by segment
// Block size and block counts follow from the segment length, so they are not stored.

public enum RecoveryError: Error, Equatable {
    case damagedRecoveryFile, contentMismatch, tooDamaged, cancelled, io(Int32)
}

public enum RecoveryFile {
    /// Reads the open descriptor from offset 0 with pread and writes recovery data for it to `url` atomically
    /// (temp file in the same directory, fsync, rename). Throws .contentMismatch, leaving nothing behind, if the bytes read do not hash to `expected`.
    public static func create(for fd: Int32, expected: Data, at url: URL, isCancelled: () -> Bool) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RecoveryError.io(errno) }
        let size = Int(info.st_size)
        guard size < sizeLimit else { throw RecoveryError.io(EFBIG) }

        var temporary = Array(url.deletingLastPathComponent().appendingPathComponent(".recovery-XXXXXX").path.utf8CString)
        let out = temporary.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) } // mode 0600
        guard out >= 0 else { throw RecoveryError.io(errno) }
        let temporaryPath = temporary.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        var renamed = false
        defer {
            close(out)
            if !renamed { unlink(temporaryPath) }
        }

        var meta = magic
        append(UInt32(1), to: &meta)
        append(UInt64(size), to: &meta)
        meta += expected
        var parityOffset = metadataSize(size) + 32
        var whole = SHA256()

        for index in 0..<segmentCount(size) {
            let segment = Segment(size: size, index: index)
            let blockSize = segment.blockSize
            var data = [UInt8](repeating: 0, count: segment.k * blockSize)
            var parity = [UInt8](repeating: 0, count: segment.m * blockSize)
            try data.withUnsafeMutableBytes { data in
                try parity.withUnsafeMutableBytes { parity in
                    for j in 0..<segment.k {
                        if isCancelled() { throw RecoveryError.cancelled }
                        let block = UnsafeMutableRawBufferPointer(rebasing: data[j * blockSize..<(j + 1) * blockSize])
                        let used = segment.used(j)
                        guard let count = read(fd, .init(rebasing: block[..<used]), at: index * segmentSize + j * blockSize)
                        else { throw RecoveryError.io(errno) }
                        guard count == used else { throw RecoveryError.contentMismatch }
                        whole.update(bufferPointer: .init(rebasing: block[..<used]))
                        meta += SHA256.hash(data: UnsafeRawBufferPointer(block))
                        for i in 0..<segment.m {
                            muladd(slice(parity, i, blockSize), block, coefficient(i, j))
                        }
                    }
                    for i in 0..<segment.m {
                        meta += SHA256.hash(data: UnsafeRawBufferPointer(slice(parity, i, blockSize)))
                    }
                    try write(out, .init(parity), at: parityOffset)
                    parityOffset += parity.count
                }
            }
        }

        guard Data(whole.finalize()) == expected else { throw RecoveryError.contentMismatch }
        meta += SHA256.hash(data: meta)
        try meta.withUnsafeBytes { try write(out, $0, at: 0) }
        guard fsync(out) == 0 else { throw RecoveryError.io(errno) }
        if isCancelled() { throw RecoveryError.cancelled }
        guard rename(temporaryPath, url.path) == 0 else { throw RecoveryError.io(errno) }
        renamed = true
    }

    /// True only if header, block hashes and every parity block check out and it is for `expected`.
    public static func isIntact(at url: URL, expected: Data, isCancelled: () -> Bool) throws -> Bool {
        let recovery: Opened
        do {
            recovery = try open(url, expected: expected)
        } catch RecoveryError.damagedRecoveryFile, RecoveryError.contentMismatch {
            return false
        }
        defer { close(recovery.fd) }

        var hashOffset = headerSize
        var parityOffset = recovery.meta.count + 32
        for index in 0..<segmentCount(recovery.size) {
            let segment = Segment(size: recovery.size, index: index)
            hashOffset += segment.k * 32
            var block = [UInt8](repeating: 0, count: segment.blockSize)
            for _ in 0..<segment.m {
                if isCancelled() { throw RecoveryError.cancelled }
                let good = block.withUnsafeMutableBytes {
                    read(recovery.fd, $0, at: parityOffset) == $0.count && matches($0, recovery.meta, at: hashOffset)
                }
                if !good { return false }
                hashOffset += 32
                parityOffset += segment.blockSize
            }
        }
        return recovery.length == parityOffset
    }

    /// Rebuilds the original contents from a damaged file (open fd) plus recovery data into `output` (an open, empty, writable fd). Succeeds only if the full rebuilt output's SHA-256 equals `expected`; otherwise throws.
    public static func rebuild(from damaged: Int32, using url: URL, expected: Data, into output: Int32, isCancelled: () -> Bool) throws {
        let recovery = try open(url, expected: expected)
        defer { close(recovery.fd) }

        var hashOffset = headerSize
        var parityOffset = recovery.meta.count + 32
        var whole = SHA256()
        for index in 0..<segmentCount(recovery.size) {
            let segment = Segment(size: recovery.size, index: index)
            let blockSize = segment.blockSize
            let start = index * segmentSize
            var data = [UInt8](repeating: 0, count: segment.k * blockSize)
            try data.withUnsafeMutableBytes { data in
                var erased: [Int] = []
                for j in 0..<segment.k {
                    if isCancelled() { throw RecoveryError.cancelled }
                    let block = slice(data, j, blockSize)
                    let used = segment.used(j)
                    // Unreadable, short and altered blocks are all simply missing.
                    if read(damaged, .init(rebasing: block[..<used]), at: start + j * blockSize) != used
                        || !matches(block, recovery.meta, at: hashOffset + j * 32) {
                        erased.append(j)
                    }
                }
                hashOffset += segment.k * 32

                if !erased.isEmpty {
                    var rows: [Int] = []
                    var syndromes = [UInt8](repeating: 0, count: erased.count * blockSize)
                    try syndromes.withUnsafeMutableBytes { syndromes in
                        for i in 0..<segment.m where rows.count < erased.count {
                            if isCancelled() { throw RecoveryError.cancelled }
                            let syndrome = slice(syndromes, rows.count, blockSize)
                            if read(recovery.fd, syndrome, at: parityOffset + i * blockSize) == blockSize,
                               matches(syndrome, recovery.meta, at: hashOffset + i * 32) {
                                rows.append(i)
                            }
                        }
                        guard rows.count == erased.count else { throw RecoveryError.tooDamaged }

                        // Remove the surviving blocks from the parity, leaving equations in the erased ones only.
                        for j in 0..<segment.k where !erased.contains(j) {
                            if isCancelled() { throw RecoveryError.cancelled }
                            for (r, i) in rows.enumerated() {
                                muladd(slice(syndromes, r, blockSize), slice(data, j, blockSize), coefficient(i, j))
                            }
                        }
                        let inverse = invert(rows.map { i in erased.map { coefficient(i, $0) } })
                        for (e, j) in erased.enumerated() {
                            if isCancelled() { throw RecoveryError.cancelled }
                            let target = slice(data, j, blockSize)
                            target.initializeMemory(as: UInt8.self, repeating: 0)
                            for r in rows.indices {
                                muladd(target, slice(syndromes, r, blockSize), inverse[e][r])
                            }
                        }
                    }
                }

                let contents = UnsafeRawBufferPointer(rebasing: data[..<segment.length])
                whole.update(bufferPointer: contents)
                try write(output, contents, at: start)
            }
            hashOffset += segment.m * 32
            parityOffset += segment.m * blockSize
        }
        guard Data(whole.finalize()) == expected else { throw RecoveryError.contentMismatch }
    }

    // MARK: - Layout

    private static let magic = Array("HFRECOV\0".utf8)
    private static let headerSize = 52
    private static let segmentSize = 64 << 20
    /// 16 TiB. Keeps the size arithmetic far from overflow and the metadata of a hostile file under 1 GiB.
    private static let sizeLimit = 1 << 44

    private struct Segment {
        let length: Int

        init(size: Int, index: Int) { length = min(segmentSize, size - index * segmentSize) }

        var blockSize: Int { max(4096, ((length + 63) / 64 + 4095) / 4096 * 4096) }
        var k: Int { (length + blockSize - 1) / blockSize }
        var m: Int { (k + 9) / 10 }
        func used(_ j: Int) -> Int { min(blockSize, length - j * blockSize) }
    }

    private static func segmentCount(_ size: Int) -> Int { (size + segmentSize - 1) / segmentSize }

    /// Header plus block hashes, without the trailing checksum. Constant time, so it is safe on an untrusted size.
    private static func metadataSize(_ size: Int) -> Int {
        let count = segmentCount(size)
        guard count > 0 else { return headerSize }
        let full = Segment(size: segmentSize, index: 0), last = Segment(size: size, index: count - 1)
        return headerSize + 32 * ((count - 1) * (full.k + full.m) + last.k + last.m)
    }

    private struct Opened {
        let fd: Int32
        let size: Int
        let length: Int
        let meta: [UInt8]
    }

    /// Opens a recovery file and returns its checksummed metadata. The caller closes `fd`.
    private static func open(_ url: URL, expected: Data) throws -> Opened {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RecoveryError.io(errno) }
        var keep = false
        defer { if !keep { close(fd) } }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RecoveryError.io(errno) }
        let length = Int(info.st_size)

        func bytes(_ count: Int, at offset: Int) throws -> [UInt8] {
            var result = [UInt8](repeating: 0, count: count)
            guard let got = result.withUnsafeMutableBytes({ read(fd, $0, at: offset) }) else { throw RecoveryError.io(errno) }
            guard got == count else { throw RecoveryError.damagedRecoveryFile }
            return result
        }

        let header = try bytes(headerSize, at: 0)
        let version = header[8..<12].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let stored = header[12..<20].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard header.starts(with: magic), version == 1, stored < sizeLimit else { throw RecoveryError.damagedRecoveryFile }
        let size = Int(stored)
        let metaSize = metadataSize(size)
        guard metaSize <= length - 32 else { throw RecoveryError.damagedRecoveryFile }

        let meta = try bytes(metaSize, at: 0)
        let checksum = try bytes(32, at: metaSize)
        guard checksum.elementsEqual(SHA256.hash(data: meta)) else { throw RecoveryError.damagedRecoveryFile }
        guard meta[20..<52].elementsEqual(expected) else { throw RecoveryError.contentMismatch }
        keep = true
        return Opened(fd: fd, size: size, length: length, meta: meta)
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes += $0 }
    }

    private static func matches(_ block: UnsafeMutableRawBufferPointer, _ meta: [UInt8], at offset: Int) -> Bool {
        meta[offset..<offset + 32].elementsEqual(SHA256.hash(data: UnsafeRawBufferPointer(block)))
    }

    // MARK: - Code

    /// Cauchy matrix 1 / (x_i + y_j) with x = 64 + parity row and y = data column: every square submatrix is invertible.
    private static func coefficient(_ i: Int, _ j: Int) -> UInt8 { hf_gf_inv(UInt8(64 + i) ^ UInt8(j)) }

    private static func slice(_ buffer: UnsafeMutableRawBufferPointer, _ index: Int, _ size: Int) -> UnsafeMutableRawBufferPointer {
        .init(rebasing: buffer[index * size..<(index + 1) * size])
    }

    private static func muladd(_ target: UnsafeMutableRawBufferPointer, _ source: UnsafeMutableRawBufferPointer, _ c: UInt8) {
        hf_gf_muladd(target.baseAddress!.assumingMemoryBound(to: UInt8.self),
                     source.baseAddress!.assumingMemoryBound(to: UInt8.self), c, target.count)
    }

    /// Gauss-Jordan. The matrix is a Cauchy submatrix, so every leading pivot is non-zero and no row swaps are needed.
    private static func invert(_ matrix: [[UInt8]]) -> [[UInt8]] {
        let n = matrix.count
        var rows = matrix.enumerated().map { r, row in row + (0..<n).map { UInt8($0 == r ? 1 : 0) } }
        for column in 0..<n {
            let scale = hf_gf_inv(rows[column][column])
            rows[column] = rows[column].map { hf_gf_mul($0, scale) }
            for r in 0..<n where r != column {
                let factor = rows[r][column]
                rows[r] = zip(rows[r], rows[column]).map { $0 ^ hf_gf_mul(factor, $1) }
            }
        }
        return rows.map { Array($0[n...]) }
    }

    // MARK: - I/O

    /// Bytes read, fewer than asked only at end of file; nil (with errno set) on a read error.
    private static func read(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer, at offset: Int) -> Int? {
        var done = 0
        while done < buffer.count {
            let n = pread(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset + done))
            if n == 0 { break }
            if n > 0 { done += n } else if errno != EINTR { return nil }
        }
        return done
    }

    private static func write(_ fd: Int32, _ buffer: UnsafeRawBufferPointer, at offset: Int) throws {
        var done = 0
        while done < buffer.count {
            let n = pwrite(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset + done))
            if n > 0 { done += n } else if n == 0 || errno != EINTR { throw RecoveryError.io(n == 0 ? EIO : errno) }
        }
    }
}
