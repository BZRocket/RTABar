import Foundation

/// Thread-safe ring of mono samples. The audio thread writes; the RTA reads the latest block.
final class SampleRing: @unchecked Sendable {
    private let capacity = 1 << 15          // 32768 samples, must be a power of two
    private let mask = (1 << 15) - 1
    private let buffer: UnsafeMutablePointer<Float>
    private var writeCount = 0              // total samples ever written
    private let lock = NSLock()

    init() {
        buffer = UnsafeMutablePointer<Float>.allocate(capacity: 1 << 15)
        buffer.initialize(repeating: 0, count: 1 << 15)
    }

    deinit {
        buffer.deallocate()
    }

    /// Appends `count` samples (count must not exceed the ring capacity).
    func write(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0, count <= capacity else { return }
        // The audio thread must never wait on the UI. If the reader holds the lock
        // right now, drop this block (a few ms of RTA data) instead of blocking.
        guard lock.try() else { return }
        defer { lock.unlock() }
        let start = writeCount & mask
        let firstChunk = min(count, capacity - start)
        buffer.advanced(by: start).update(from: samples, count: firstChunk)
        if firstChunk < count {
            buffer.update(from: samples.advanced(by: firstChunk), count: count - firstChunk)
        }
        writeCount += count
    }

    /// Copies the most recent `count` samples (oldest first) into `destination`.
    /// Anything older than what has been written so far is filled with zeros.
    func readLatest(into destination: UnsafeMutablePointer<Float>, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        let available = min(writeCount, capacity)
        let n = min(count, available)
        let missing = count - n
        if missing > 0 {
            destination.update(repeating: 0, count: missing)
        }
        var source = (writeCount - n) & mask
        for i in 0..<n {
            destination[missing + i] = buffer[source]
            source = (source + 1) & mask
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        writeCount = 0
        buffer.update(repeating: 0, count: capacity)
    }
}
