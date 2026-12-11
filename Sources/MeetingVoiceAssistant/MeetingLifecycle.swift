import Foundation

struct MeetingLifecycle: Codable, Sendable {
    static let initialDuration: TimeInterval = 3 * 3_600
    static let responseDuration: TimeInterval = 30 * 60
    let started: Date
    private(set) var reminderAt: Date
    private(set) var frontendAt: Date

    var deadline: Date { reminderAt.addingTimeInterval(Self.responseDuration) }
    var interruptionDeadline: Date { started.addingTimeInterval(Self.initialDuration) }

    init(started: Date, now: Date) {
        self.started = started
        reminderAt = started.addingTimeInterval(Self.initialDuration)
        frontendAt = now
    }

    mutating func deferReminder(at now: Date) {
        reminderAt = now.addingTimeInterval(3_600)
        frontendAt = now
    }

    mutating func heartbeat(at now: Date) {
        frontendAt = now
    }

    func workerDeadline(at now: Date) -> Date {
        now.timeIntervalSince(frontendAt) >= 45 ? min(interruptionDeadline, deadline) : deadline
    }

    static func read(in directory: URL) -> Self? {
        guard let data = try? Data(contentsOf: directory.appending(path: "lifecycle.json")) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appending(path: "lifecycle.json"), options: .atomic)
    }
}
