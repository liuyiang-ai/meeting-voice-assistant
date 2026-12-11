import Darwin
import Foundation

enum OwnedChildProcess {
    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }
}
