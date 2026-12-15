import Testing
import Foundation
@testable import AetherEngine

/// A newer seek ends the read parked on the position an older seek asked for. Without it that read
/// held the demuxer's access lock until the old position's first bytes arrived (up to the stall
/// timeout), so a scrub made while the previous one was still loading waited out the previous one's
/// download before its own could start.
@Suite(.offCooperativePool)
struct AVIOReaderNewerSeekInterruptTests {

    private static let totalSize: Int64 = 64 * 1024 * 1024
    /// Everything from here answers the 206 header and then never sends a byte: the position an
    /// earlier seek asked for, on an origin that is slow to start a new range.
    private static let silentFrom: Int64 = 32 * 1024 * 1024
    private static let sliceSize = 128 * 1024

    /// One read run off the test's thread, so a parked read never blocks the test itself.
    private final class PendingRead: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int32?
        var result: Int32? { lock.lock(); defer { lock.unlock() }; return value }
        func finish(_ n: Int32) { lock.lock(); value = n; lock.unlock() }
    }

    private static func startRead(_ reader: AVIOReader) -> PendingRead {
        let pending = PendingRead()
        DispatchQueue.global().async {
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: sliceSize)
            defer { buf.deallocate() }
            pending.finish(reader.read(into: buf, size: Int32(sliceSize)))
        }
        return pending
    }

    private static func silentOrigin() throws -> ThrottledOriginServer {
        let silentFrom = Self.silentFrom
        let serverMaybe = ThrottledOriginServer(
            totalSize: totalSize,
            respond: { _, offset, _ in offset >= silentFrom ? .serveThenGoSilent(afterBytes: 0) : .serve206 }
        )
        return try #require(serverMaybe)
    }

    @Test("a read parked on a position a newer seek replaced ends at once", .timeLimit(.minutes(1)))
    func interruptEndsTheParkedRead() async throws {
        let server = try Self.silentOrigin()
        defer { server.stop() }
        // A stall timeout far past the budget below, so only the interrupt can end the read in time.
        let reader = AVIOReader(url: URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!,
                                connStallTimeout: 30)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        // The older seek: its read goes out for the silent position and parks for its first byte.
        let target = Self.silentFrom + 8 * 1024 * 1024
        #expect(reader.seek(offset: target, whence: SEEK_SET) == target)
        let parked = Self.startRead(reader)
        try await waitFor { server.requestedRanges.contains { $0.start >= Self.silentFrom } }
        #expect(parked.result == nil, "the read should still be waiting for the silent position")

        // The newer seek.
        reader.interruptRead()
        let ended = try await waitFor(upTo: .seconds(2)) { parked.result != nil }
        #expect(ended, "the parked read must end at the interrupt, not ride the 30 s stall timeout")
        #expect(parked.result == -1, "an interrupted read is an abort, never data or end of file")

        // The newer seek's reposition lifts the interrupt and reads its own position.
        reader.clearReadInterrupt()
        #expect(reader.seek(offset: 1024 * 1024, whence: SEEK_SET) == 1024 * 1024)
        let next = Self.startRead(reader)
        try await waitFor { next.result != nil }
        #expect((next.result ?? 0) > 0, "the reader must stay usable after an interrupt: \(String(describing: next.result))")
    }

    @Test("an interrupt holds until the next reposition lifts it", .timeLimit(.minutes(1)))
    func interruptHoldsUntilCleared() async throws {
        let server = try Self.silentOrigin()
        defer { server.stop() }
        let reader = AVIOReader(url: URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        // No read in flight: the interrupt still reaches the next one, so an old read that starts
        // after the seek's interrupt and before its reposition cannot slip through.
        reader.interruptRead()
        let refused = Self.startRead(reader)
        try await waitFor { refused.result != nil }
        #expect(refused.result == -1)

        reader.clearReadInterrupt()
        let served = Self.startRead(reader)
        try await waitFor { served.result != nil }
        #expect((served.result ?? 0) > 0, "after the reposition the reader reads again: \(String(describing: served.result))")
    }
}
