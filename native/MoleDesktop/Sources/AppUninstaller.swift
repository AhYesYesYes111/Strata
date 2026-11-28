import AppKit
import Foundation

struct AppUninstallPlan {
    let appURL: URL
    fileprivate let token: String
    let relatedPaths: [String]
    let personalPaths: [String]
    let reviewOnlyPaths: [String]
    fileprivate let notices: [ReportText]
    var notes: [String] { notices.map(\.value) }
}

enum AppUninstaller {
    private struct Preview: Decodable {
        let token, application: String
        let automatic, personal, reviewOnly, notes: [String]
    }

    static func preview(_ appURL: URL) async throws -> AppUninstallPlan {
        try await BundledMole.shared.perform {
            try validateApplication(appURL)
            let output = try await run(["preview", appURL.path])
            guard let preview = try? JSONDecoder().decode(Preview.self, from: output),
                  preview.application == appURL.path, !preview.token.isEmpty else {
                throw ReportText("无法核对卸载清单。请重新预览。", "Could not verify the removal list. Preview it again.")
            }
            return AppUninstallPlan(appURL: appURL, token: preview.token,
                                    relatedPaths: preview.automatic.filter { $0 != appURL.path },
                                    personalPaths: preview.personal, reviewOnlyPaths: preview.reviewOnly,
                                    notices: preview.notes.map(note))
        }
    }

    static func apply(_ plan: AppUninstallPlan, personalPaths: Set<String>) async throws {
        try await BundledMole.shared.perform {
            try validateApplication(plan.appURL)
            guard personalPaths.isSubset(of: Set(plan.personalPaths)) else { throw failure("selection") }
            let selected = personalPaths.sorted()
            _ = try await run(["apply", plan.appURL.path, plan.token] + selected,
                              reviewedPaths: [plan.appURL.path] + plan.relatedPaths + selected)
        }
    }

    private static func validateApplication(_ url: URL) throws {
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        let identifier = Bundle(url: url)?.bundleIdentifier
        guard target != Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL,
              identifier == nil || identifier != Bundle.main.bundleIdentifier else { throw failure("protected") }
        if let identifier, NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
            $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == target
        }) { throw failure("running") }
    }

    private static func note(_ code: String) -> ReportText {
        switch code {
        case "shared": return ReportText("其他副本可能还在使用关联文件，已保留这些文件。", "Related files are kept because another copy may use them.")
        case "scanIncomplete": return ReportText("部分位置未完成扫描，仅列出已核实的文件。", "Some locations could not be scanned. Only verified files are listed.")
        case "steam": return ReportText("Steam 游戏数据将保留。", "Steam game data will be kept.")
        default: return ReportText(code, code)
        }
    }

    private static func failure(_ code: String, reviewedPaths: [String] = []) -> ReportText {
        switch code {
        case "protected": return ReportText("此应用受保护，无法在 Strata 中卸载。", "This app is protected and cannot be removed in Strata.")
        case "running": return ReportText("请先退出目标应用，再重新预览。", "Quit the app, then preview the uninstall again.")
        case "processState": return ReportText("无法确认目标应用是否已退出。请退出该应用并重新预览。", "Could not verify whether the app is running. Quit the app and preview again.")
        case "changed", "selection": return ReportText("卸载清单已变化，请重新预览并选择文件。", "The removal list has changed. Preview it again and review your selection.")
        case "permissions": return ReportText("当前用户没有足够权限将这些文件移到废纸篓。", "Your account does not have permission to move these files to the Trash.")
        case "managed": return ReportText("此应用由 Homebrew 管理。请使用 Homebrew 卸载。", "This app is managed by Homebrew. Uninstall it with Homebrew.")
        case "vendor": return ReportText("请使用软件开发者提供的卸载工具。", "Use the uninstaller provided by the app developer.")
        case "partial":
            let fm = FileManager.default
            let remaining = reviewedPaths.filter {
                fm.fileExists(atPath: $0) || (try? fm.destinationOfSymbolicLink(atPath: $0)) != nil
            }
            guard !remaining.isEmpty else {
                return ReportText("卸载未全部完成。请核对废纸篓和 Mole 操作记录。", "The uninstall was incomplete. Check the Trash and the Mole operation log.")
            }
            let paths = remaining.joined(separator: "\n")
            return ReportText("卸载未全部完成。以下已确认的路径目前仍然存在。\n\n" + paths,
                              "The uninstall was incomplete. These reviewed paths still exist.\n\n" + paths)
        default: return ReportText("卸载工具未完成操作。请查看 Mole 操作记录。", "The uninstaller could not finish. Check the Mole operation log.")
        }
    }

    private static func run(_ arguments: [String], reviewedPaths: [String] = []) async throws -> Data {
        try Task.checkCancellation()
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("mole-cli/bin/desktop-uninstall.sh"),
              FileManager.default.isExecutableFile(atPath: script.path) else {
            throw ReportText("找不到随 Strata 提供的卸载工具。请重新安装此版本。", "The bundled uninstaller is missing. Reinstall this version of Strata.")
        }
        // Keep stdout (JSON) separate from Mole's diagnostics, even when either stream exceeds a pipe buffer.
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let output = temp.appendingPathComponent("output")
        let errors = temp.appendingPathComponent("errors")
        try Data().write(to: output)
        try Data().write(to: errors)
        let stdout = try FileHandle(forWritingTo: output)
        let stderr = try FileHandle(forWritingTo: errors)
        defer { try? stdout.close(); try? stderr.close() }

        let process = BundledMole.process(script)
        process.arguments = arguments
        process.environment = BundledMole.environment
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                              object: nil, queue: nil) { _ in
            BundledMole.signalProcess(process, SIGTERM)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        do {
            while process.isRunning {
                if ContinuousClock.now >= deadline {
                    throw ReportText("卸载工具超时，请核对应用和废纸篓后重试。", "The uninstaller timed out. Check the app and Trash before retrying.")
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        } catch {
            await BundledMole.stop(process)
            throw error
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let lines = (try? String(contentsOf: errors, encoding: .utf8))?.split(separator: "\n")
            let prefix = "STRATA_UNINSTALL_ERROR "
            let code = lines?.last(where: { $0.hasPrefix(prefix) })?.dropFirst(prefix.count)
            throw failure(code.map(String.init) ?? "", reviewedPaths: reviewedPaths)
        }
        return try Data(contentsOf: output)
    }
}
