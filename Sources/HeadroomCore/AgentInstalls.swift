import Foundation

/// Which coding agents are on this Mac, for Settings → Limits. Apps opened
/// from the Dock don't get the shell's PATH, so the usual install places are
/// checked directly; when no command-line tool is found, the agent's data
/// folder still counts. Only existence is checked: nothing is opened or run.
public enum AgentInstalls {
    public enum Tool: String, CaseIterable, Sendable {
        case claudeCode, codex, ante

        public var title: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .codex: return "Codex"
            case .ante: return "Ante"
            }
        }
        /// Paths relative to the home folder, or absolute.
        var commandPaths: [String] {
            switch self {
            case .claudeCode:
                return [".claude/local/claude", ".local/bin/claude", ".npm-global/bin/claude",
                        "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            case .codex:
                return [".local/bin/codex", ".npm-global/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
            case .ante:
                return [AnteClaudeQuotaSource.executablePath]
            }
        }
        var folder: String {
            switch self {
            case .claudeCode: return ".claude"
            case .codex: return ".codex"
            case .ante: return ".ante"
            }
        }
    }

    public struct Found: Equatable, Sendable {
        public var tool: Tool
        /// The command-line tool, when one was found.
        public var command: String?
    }

    public static func detect(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Found] {
        let files = FileManager.default
        func resolve(_ path: String) -> String {
            path.hasPrefix("/") ? path : home.appendingPathComponent(path).path
        }
        return Tool.allCases.compactMap { tool in
            let command = tool.commandPaths.map(resolve).first { files.isExecutableFile(atPath: $0) }
            var isDirectory: ObjCBool = false
            let folder = files.fileExists(atPath: resolve(tool.folder), isDirectory: &isDirectory) && isDirectory.boolValue
            return command != nil || folder ? Found(tool: tool, command: command) : nil
        }
    }

    /// Ante's installer, shown in Settings with a copy button.
    public static let anteInstallCommand = "curl -fsSL https://ante.run/install.sh | bash"
    public static let anteURL = URL(string: "https://ante.run")!
}
