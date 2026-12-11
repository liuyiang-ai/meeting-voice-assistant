import Foundation

@MainActor
final class CaptionSentenceAssembler {
    struct Segment {
        let id: String
        let text: String
        let audio: Range<Int>?
        var joinedDraftID: String? = nil
    }

    private let publish: (Segment) -> Void
    private var pending: Segment?
    private var timer: Task<Void, Never>?

    init(publish: @escaping (Segment) -> Void) {
        self.publish = publish
    }

    func submit(_ segment: Segment) {
        if let first = pending {
            if let joined = Self.join(first, segment) {
                cancel()
                publish(joined)
                return
            }
            flush()
        }
        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.last.map({ ",，、:：".contains($0) }) == true
            || text.range(of: #"(?i)(\b(?:and|or|because|if|but|the)|因为|如果|以及|但是|然后)$"#,
                          options: .regularExpression) != nil
        else {
            publish(segment)
            return
        }
        pending = segment
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(950)) }
            catch { return }
            self?.flush()
        }
    }

    func flush() {
        let segment = pending
        cancel()
        if let segment { publish(segment) }
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        pending = nil
    }

    private static func join(_ first: Segment, _ second: Segment) -> Segment? {
        var left = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var right = second.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var audio: Range<Int>?
        if let a = first.audio, let b = second.audio {
            guard b.lowerBound >= a.lowerBound, b.upperBound > a.upperBound,
                  b.lowerBound - a.upperBound <= 19_200,
                  b.upperBound - a.lowerBound <= 320_000 else { return nil }
            if a.overlaps(b) {
                // Remove repeated text only when both the audio and the literal boundary agree.
                while left.last.map({ ",，、:：".contains($0) }) == true { left.removeLast() }
                let maxOverlap = min(left.count, right.count, 32)
                guard maxOverlap >= 3,
                      let overlap = (3...maxOverlap).reversed().first(where: {
                          left.suffix($0) == right.prefix($0)
                      }) else { return nil }
                right = String(right.dropFirst(overlap)).trimmingCharacters(in: .whitespaces)
            }
            audio = a.lowerBound..<b.upperBound
        } else {
            // A join without a complete audio range cannot be submitted to Whisper.
            audio = nil
        }
        guard !left.isEmpty, !right.isEmpty, left.count + right.count <= 360 else { return nil }
        let englishBoundary = left.last?.isASCII == true && right.first?.isASCII == true
        let separator = englishBoundary ? " " : ""
        return Segment(id: first.id, text: left + separator + right, audio: audio, joinedDraftID: second.id)
    }
}
