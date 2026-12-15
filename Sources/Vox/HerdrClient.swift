import Foundation

public struct HerdrPane: Codable, Sendable, Equatable {
    public let paneId: String
    public let focused: Bool
    public let agent: String?
    public let cwd: String?
    public let terminalTitle: String?

    enum CodingKeys: String, CodingKey {
        case paneId = "pane_id"
        case focused
        case agent
        case cwd
        case terminalTitle = "terminal_title"
    }
}

private struct HerdrPaneListEnvelope: Decodable {
    struct Result: Decodable {
        let panes: [HerdrPane]
    }
    let result: Result
}

public enum HerdrClient {
    public static func parseFocusedPane(from data: Data) -> HerdrPane? {
        guard let envelope = try? JSONDecoder().decode(HerdrPaneListEnvelope.self, from: data) else {
            return nil
        }
        return envelope.result.panes.first(where: { $0.focused })
    }

    public static func focusedPane(timeoutSeconds: Double = 0.35) -> HerdrPane? {
        guard let executable = resolveHerdrExecutable() else {
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["pane", "list"]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }

        guard process.terminationStatus == 0 else {
            return nil
        }

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        return parseFocusedPane(from: data)
    }

    private static func resolveHerdrExecutable() -> String? {
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/herdr").path,
            "/opt/homebrew/bin/herdr",
            "/usr/local/bin/herdr",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
