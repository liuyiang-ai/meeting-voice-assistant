import Foundation
import MeetingCore

// Owned by the console view. Retained array snapshots make storage identity a
// safe fast path because mutations of either array must use copy-on-write.
final class CaptionParagraphCache {
    private var olderSnapshot: [CommittedSubtitle] = []
    private var currentSnapshot: [CommittedSubtitle] = []
    private var cached: [[CommittedSubtitle]] = []
    private var paragraphStarts: [Int] = []

    private(set) var lastComparedRowCount = 0
    private(set) var lastRecomputedRowCount = 0

    func paragraphs(older: [CommittedSubtitle], current: [CommittedSubtitle]) -> [[CommittedSubtitle]] {
        lastComparedRowCount = 0
        lastRecomputedRowCount = 0
        let sameOlder = Self.sharesStorage(olderSnapshot, older)
        let sameCurrent = Self.sharesStorage(currentSnapshot, current)
        if sameOlder && sameCurrent { return cached }

        let oldCount = olderSnapshot.count + currentSnapshot.count
        let newCount = older.count + current.count
        var common = sameOlder ? older.count : 0
        while common < min(oldCount, newCount) {
            let old = Self.row(at: common, older: olderSnapshot, current: currentSnapshot)
            let new = Self.row(at: common, older: older, current: current)
            lastComparedRowCount += 1
            guard old == new else { break }
            common += 1
        }
        olderSnapshot = older
        currentSnapshot = current
        if common == oldCount && common == newCount { return cached }

        // Restart at the paragraph containing the last unchanged raw row.
        // Its first row may have room for the changed or appended rows.
        var low = 0
        var high = paragraphStarts.count
        while low < high {
            let middle = (low + high) / 2
            if paragraphStarts[middle] < common { low = middle + 1 }
            else { high = middle }
        }
        let keep = max(0, low - 1)
        let start = low > 0 ? paragraphStarts[keep] : 0
        cached.removeSubrange(keep...)
        paragraphStarts.removeSubrange(keep...)

        for index in start..<newCount {
            lastRecomputedRowCount += 1
            let subtitle = Self.row(at: index, older: older, current: current)
            guard !subtitle.originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let previous = cached.last,
               previous.count < 4,
               previous.first?.identity.generation == subtitle.identity.generation,
               previous.first?.speaker == subtitle.speaker,
               previous.reduce(subtitle.originalText.count, { $0 + $1.originalText.count }) <= 260 {
                cached[cached.count - 1].append(subtitle)
            } else {
                paragraphStarts.append(index)
                cached.append([subtitle])
            }
        }
        return cached
    }

    private static func row(at index: Int, older: [CommittedSubtitle], current: [CommittedSubtitle]) -> CommittedSubtitle {
        index < older.count ? older[index] : current[index - older.count]
    }

    private static func sharesStorage(_ lhs: [CommittedSubtitle], _ rhs: [CommittedSubtitle]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }
}
