// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// Why sideloading an update package over Recovery's ADB protocol failed.
public enum AdbSideloadError: Error, Equatable, Sendable {
    case emptyPackage
    case notAZipArchive
    case notInSideloadMode
    case verificationOrInstallFailed
    case badBlockRequest(String)
    case readFailed(Int32)
}

/// Streams a `.zip` package to Recovery's `minadbd` over AOSP's
/// `sideload-host:<fileSize>:<blockSize>` block-serving protocol.
public enum AdbSideload {
    public static let blockSize = 65_536
    public static let doneToken = "DONEDONE"
    public static let failToken = "FAILFAIL"
    private static let commandLength = 8
    private static let zipLocalHeader: [UInt8] = [0x50, 0x4B, 0x03, 0x04]

    /// Opens the local `.zip` at `url` and verifies it is a non-empty archive.
    public static func inspectPackage(at url: URL) throws -> UInt64 {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw AdbSideloadError.readFailed(errno) }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw AdbSideloadError.readFailed(errno) }
        guard info.st_size > 0 else { throw AdbSideloadError.emptyPackage }
        let fileSize = UInt64(info.st_size)

        let header = try readBlock(descriptor: fd, offset: 0, count: zipLocalHeader.count)
        guard header.count == zipLocalHeader.count, Array(header) == zipLocalHeader else {
            throw AdbSideloadError.notAZipArchive
        }
        return fileSize
    }

    /// Streams the `.zip` at `url` to `minadbd` on `connection`, calling `touch`
    /// on every request and reporting distinct-byte progress (`0...fileSize`).
    public static func send(
        at url: URL, on connection: AdbConnection,
        progress: (_ sent: Int64, _ total: Int64) -> Void = { _, _ in },
        touch: () -> Void = {}
    ) throws {
        let fileSize = try inspectPackage(at: url)
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw AdbSideloadError.readFailed(errno) }
        defer { Darwin.close(fd) }

        let stream: AdbStream
        do {
            stream = try connection.open("sideload-host:\(fileSize):\(blockSize)")
        } catch let error as AdbError {
            if case .serviceRefused = error, !connection.banner.text.hasPrefix("sideload") {
                throw AdbSideloadError.notInSideloadMode
            }
            throw error
        }
        defer { stream.close() }

        let totalBlocks = (fileSize + UInt64(blockSize) - 1) / UInt64(blockSize)
        var servedBlocks = Set<UInt64>()
        var pending = Data()
        let totalSigned = Int64(clamping: fileSize)
        progress(0, totalSigned)

        while true {
            while pending.count < commandLength {
                guard let chunk = try stream.read() else {
                    if !connection.banner.text.hasPrefix("sideload"), servedBlocks.isEmpty, pending.isEmpty {
                        throw AdbSideloadError.notInSideloadMode
                    }
                    throw AdbError.streamClosed
                }
                pending.append(chunk)
            }

            let tokenBytes = pending.prefix(commandLength)
            pending.removeFirst(commandLength)
            let token = String(decoding: tokenBytes, as: UTF8.self)
            touch()

            switch token {
            case doneToken:
                progress(totalSigned, totalSigned)
                return
            case failToken:
                throw AdbSideloadError.verificationOrInstallFailed
            default:
                guard let block = parseBlockIndex(token), block < totalBlocks else {
                    throw AdbSideloadError.badBlockRequest(token)
                }
                let offset = block * UInt64(blockSize)
                let expected = Int(min(UInt64(blockSize), fileSize - offset))
                let data = try readBlock(descriptor: fd, offset: off_t(offset), count: expected)
                guard data.count == expected else { throw AdbSideloadError.readFailed(EIO) }
                try stream.write(data)
                if servedBlocks.insert(block).inserted {
                    let covered = min(fileSize, UInt64(servedBlocks.count) * UInt64(blockSize))
                    progress(Int64(clamping: covered), totalSigned)
                }
            }
        }
    }

    private static func parseBlockIndex(_ token: String) -> UInt64? {
        guard token.utf8.count == commandLength,
              token.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        else { return nil }
        return UInt64(token)
    }

    private static func readBlock(descriptor fd: Int32, offset: off_t, count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let got = buffer.withUnsafeMutableBytes {
                Darwin.pread(fd, $0.baseAddress! + done, count - done, offset + off_t(done))
            }
            if got > 0 {
                done += got
            } else if got == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw AdbSideloadError.readFailed(errno)
            }
        }
        return Data(buffer[..<done])
    }
}
