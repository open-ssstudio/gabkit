// GabKit iOS glue: the record queue shared by the store and identity glue.
//
// Callbacks (StoreKit tasks, Game Center completion handlers) only enqueue records; the game thread drains them with
// the `gk_*_poll` functions. A record is UTF-8 fields separated by U+001F, the same format the Android glue sends
// (host/src/glue_wire.zig parses both). unverified: iOS compile (no iOS SDK on the build machine).

import Foundation

final class GkRecordQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[UInt8]] = []
    /// A game that never polls must not grow this without bound: the oldest record is dropped past the cap.
    private let cap = 512

    func push(_ fields: [String]) {
        let line = fields.map { $0.replacingOccurrences(of: "\u{1F}", with: " ") }.joined(separator: "\u{1F}")
        lock.lock()
        defer { lock.unlock() }
        if items.count >= cap { items.removeFirst() }
        items.append(Array(line.utf8))
    }

    /// Copies the next record into `out`. Returns its length, 0 when there is none, -1 when it does not fit (the record
    /// is dropped, so the queue keeps moving).
    func poll(_ out: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard !items.isEmpty else { return 0 }
        let record = items.removeFirst()
        guard record.count <= capacity else { return -1 }
        record.withUnsafeBufferPointer { source in
            out.update(from: source.baseAddress!, count: record.count)
        }
        return Int64(record.count)
    }
}
