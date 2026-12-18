import Foundation
import Combine

/// One main-actor owner for background lookups and all Pi sessions in this app.
@MainActor
final class DoubaoBudget: ObservableObject {
    static let shared = DoubaoBudget(file: MeetingArchive.root.deletingLastPathComponent()
        .appending(path: "doubao-budget.json"))

    struct Call: Codable {
        let id: UUID
        let meeting: UUID
        let research: UUID?
        let started: Date
        let items: Int
        var outcome: String?
        var accepted = 0
    }

    struct State: Codable {
        var calls: [Call] = []
        var stopped: Set<UUID> = []
        var until = Date.distantPast
        var needsLogin = false
        var consecutive = 0
    }

    private let file: URL
    @Published private(set) var state = State()
    @Published private(set) var unavailable = false
    init(file: URL) {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            do { state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
            catch { unavailable = true }
        }
    }

    private func commit(_ next: State) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            state = next
            return true
        } catch {
            unavailable = true
            return false
        }
    }

    func resumeAfterLogin() {
        guard !unavailable else { return }
        var next = state
        next.needsLogin = false
        _ = commit(next)
    }

    func today(_ now: Date) -> [Call] {
        state.calls.filter { Calendar.current.isDate($0.started, inSameDayAs: now) }
    }

    func blocked(meeting: UUID, research: UUID?, now: Date = Date()) -> String? {
        if unavailable { return "storage" }
        if state.needsLogin { return "login" }
        if now < state.until { return "cooldown" }
        if today(now).count >= 20 { return "daily" }
        let calls = state.calls
        if let research {
            if calls.contains(where: { $0.research == research }) { return "already_used" }
        } else {
            if state.stopped.contains(meeting) { return "meeting_limit" }
            let batches = calls.filter { $0.research == nil }
            if batches.filter({ $0.meeting == meeting }).count >= 8 { return "meeting_limit" }
            if batches.filter({ now.timeIntervalSince($0.started) < 3600 }).count >= 6 { return "hourly" }
            if let last = batches.last, now.timeIntervalSince(last.started) < 300 { return "batch_interval" }
        }
        if let last = calls.last {
            if now.timeIntervalSince(last.started) < 60 { return "interval" }
            if last.outcome == nil && now.timeIntervalSince(last.started) < 720 { return "in_flight" }
        }
        return nil
    }

    func reserve(meeting: UUID, research: UUID? = nil, items: Int = 0, now: Date = Date()) -> UUID? {
        guard blocked(meeting: meeting, research: research, now: now) == nil else { return nil }
        var next = state
        let call = Call(id: UUID(), meeting: meeting, research: research, started: now, items: items)
        next.calls.append(call)
        return commit(next) ? call.id : nil
    }

    func finish(_ id: UUID, failure: String, retry: Double? = nil, accepted: Int = 0, now: Date = Date()) {
        var next = state
        guard let i = next.calls.lastIndex(where: { $0.id == id }), next.calls[i].outcome == nil else { return }
        let code = failure.isEmpty ? "ok" : MeetingResearchStore.diagnosticCode(failure)
        next.calls[i].outcome = code
        next.calls[i].accepted = accepted
        var delay = max(0, retry ?? 0)
        switch code {
        case "ok": next.consecutive = 0
        case "rate_limited":
            next.stopped.insert(next.calls[i].meeting)
            delay = max(delay, 3600)
            if today(now).contains(where: { $0.outcome == "rate_limited" }) {
                delay = max(delay, Calendar.current.dateInterval(of: .day, for: now)?.end.timeIntervalSince(now) ?? 86400)
            }
        case "captcha_required", "auth_expired": next.needsLogin = true
        default:
            next.consecutive += 1
            delay = max(delay, next.consecutive >= 2 ? 1800 : 300)
        }
        next.until = max(next.until, now.addingTimeInterval(delay))
        _ = commit(next)
    }
}
