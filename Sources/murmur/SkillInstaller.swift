import Foundation

/// Installs the bundled `murmur-meeting-notes` Agent Skill into the skills folders of other agents.
struct SkillInstaller {
    static let skillName = "murmur-meeting-notes"

    struct Target: Identifiable {
        let name: String
        /// The agent's config folder; the target is offered only when it exists.
        let root: String
        let skills: String
        var id: String { skills }
    }

    enum State { case notInstalled, upToDate, outdated }

    static let targets: [Target] = [
        Target(name: "Claude Code", root: "~/.claude", skills: "~/.claude/skills"),
        Target(name: "GitHub Copilot CLI", root: "~/.copilot", skills: "~/.copilot/skills"),
        Target(name: "Codex", root: "~/.codex", skills: "~/.codex/skills"),
        Target(name: "Gemini CLI", root: "~/.gemini", skills: "~/.gemini/skills"),
        Target(name: "Qwen Code", root: "~/.qwen", skills: "~/.qwen/skills"),
        Target(name: "pi", root: "~/.pi", skills: "~/.pi/agent/skills"),
        Target(name: "oh-my-pi", root: "~/.omp", skills: "~/.omp/agent/skills"),
        Target(name: tr("Общая папка (~/.agents)", "Shared folder (~/.agents)"), root: "~/.agents", skills: "~/.agents/skills"),
    ]

    let source: URL?
    let home: URL

    init(source: URL? = Bundle.main.url(forResource: "SKILL", withExtension: "md", subdirectory: "skills/\(skillName)"),
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.source = source
        self.home = home
    }

    private func url(_ path: String) -> URL {
        path.hasPrefix("~/") ? home.appendingPathComponent(String(path.dropFirst(2))) : URL(fileURLWithPath: path)
    }

    /// Agents that are present on this Mac, or already have the skill.
    var availableTargets: [Target] {
        Self.targets.filter {
            FileManager.default.fileExists(atPath: url($0.root).path) || state($0) != .notInstalled
        }
    }

    private func installedFile(_ target: Target) -> URL {
        url(target.skills).appendingPathComponent(Self.skillName).appendingPathComponent("SKILL.md")
    }

    func state(_ target: Target) -> State {
        let file = installedFile(target)
        guard let installed = try? Data(contentsOf: file) else { return .notInstalled }
        guard let source, let current = try? Data(contentsOf: source) else { return .upToDate }
        return installed == current ? .upToDate : .outdated
    }

    func install(_ target: Target) throws {
        guard let source else { throw TranscriptionError.toolNotFound(tr("SKILL.md (нужна собранная версия Murmur.app)", "SKILL.md (needs a built Murmur.app)")) }
        let file = installedFile(target)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: source).write(to: file, options: .atomic)
    }

    func uninstall(_ target: Target) throws {
        let dir = installedFile(target).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }
}
