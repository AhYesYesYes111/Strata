import Foundation
import Darwin

// A finished report or failure can outlive the language it was captured in.
struct ReportText: LocalizedError {
    let chinese: String
    let english: String
    var value: String { tr(chinese, english) }
    var errorDescription: String? { value }

    init(_ chinese: String, _ english: String) {
        self.chinese = chinese
        self.english = english
    }

    init(_ error: Error) {
        if let text = error as? ReportText { self = text }
        else { self.init(error.localizedDescription, error.localizedDescription) }
    }
}

// Serializes work across windows, including the recheck immediately before deletion.
actor BundledMole {
    static let shared = BundledMole()
    private var busy = false

    func perform<T>(_ work: () async throws -> T) async throws -> T {
        guard !busy else { throw ReportText("另一个 Mole 任务正在运行。请等该任务结束。", "Another Mole task is running. Wait for it to finish.") }
        busy = true
        defer { busy = false }
        return try await work()
    }

    static var environment: [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            "HOME": home.path, "USER": NSUserName(), "LOGNAME": NSUserName(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "TERM": "dumb", "LC_ALL": "C", "NO_COLOR": "1", "_MOLE_STRATA_GUI": "1"
        ]
    }

    static func process(_ executable: URL) -> Process {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        return process
    }

    static func signalProcess(_ process: Process, _ number: Int32) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        // Foundation normally gives the CLI its own process group on macOS.
        // Signal workers together only after confirming this is that group.
        let target = getpgid(pid) == pid ? -pid : pid
        _ = Darwin.kill(target, number)
    }

    static func stop(_ process: Process) async {
        signalProcess(process, SIGTERM)
        // Finish cancellation before the UI can start another preview writing
        // the same CLI ledger. The caller's task is already cancelled.
        await Task.detached {
            for _ in 0..<20 {
                guard process.isRunning else { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            signalProcess(process, SIGKILL)
            process.waitUntilExit()
        }.value
    }
}
