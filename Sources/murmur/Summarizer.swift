import Foundation

enum SummaryProvider: String, CaseIterable, Sendable {
    /// GitHub Copilot CLI (`copilot -p`), uses the Copilot subscription.
    case copilot
    /// Claude Code (`claude -p`), uses the Claude subscription.
    case claude
    case codex, pi, omp, qwen

    var title: String {
        switch self {
        case .copilot: return "GitHub Copilot CLI"
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .pi: return "pi"
        case .omp: return "oh-my-pi"
        case .qwen: return "Qwen Code"
        }
    }
    var binaryName: String { rawValue }
    /// Suggested models; an empty model name means the CLI's own default.
    var models: [String] {
        switch self {
        case .copilot: return ["claude-sonnet-5.5", "claude-haiku-5.5", "claude-haiku-4.5", "gemini-3.8-flash"]
        case .claude: return ["haiku", "sonnet"]
        case .codex, .pi, .omp, .qwen: return []
        }
    }
    var defaultModel: String { models.first ?? "" }
    /// Whether the prompt goes through stdin rather than the argument list.
    var usesStdin: Bool { self == .claude || self == .codex }

    /// Tool-less, session-less invocation: the agent only has to answer the prompt.
    func arguments(model: String, prompt: String) -> [String] {
        let modelArgs = model.isEmpty ? [] : ["--model", model]
        switch self {
        case .copilot:
            return ["-p", prompt] + modelArgs + ["-s", "--available-tools", "", "--no-custom-instructions", "--no-ask-user"]
        case .claude:
            return ["-p"] + modelArgs + ["--no-session-persistence", "--tools", "", "--disable-slash-commands"]
        case .codex:
            return ["exec"] + (model.isEmpty ? [] : ["-m", model])
                + ["-s", "read-only", "--skip-git-repo-check", "--ephemeral", "--ignore-rules", "--color", "never", "-"]
        case .pi:
            return ["-p", "--no-tools", "--no-session", "--no-extensions", "--no-skills", "--no-context-files"] + modelArgs + [prompt]
        case .omp:
            return ["-p", "--no-tools", "--no-session", "--no-extensions", "--no-skills", "--no-rules",
                    "--no-context-files", "--no-lsp"] + modelArgs + [prompt]
        case .qwen:
            return (model.isEmpty ? [] : ["-m", model]) + ["--approval-mode", "plan", prompt]
        }
    }
}

/// transcript.md -> summary.md (summary, decisions, who owes what) via an LLM CLI agent.
final class Summarizer: @unchecked Sendable {
    static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "~/.local/bin", "~/.npm-global/bin", "~/bin"]
        .map { NSString(string: $0).expandingTildeInPath }

    static let instructions = """
    You analyze transcripts of work meetings. This is not a programming task: just analyze the text below and \
    answer in Markdown. Do not run anything and do not use tools.

    Language of the answer: use the language people actually speak in the meeting (not the language of this \
    prompt or of the speaker labels). If several languages are mixed, use the dominant one.
    - If it is Russian, write the notes in Russian with the headings below.
    - If it is any other language, first write the complete notes in that language (translate the headings), \
    then a line with `---`, then the same complete notes in Russian with the headings below.

    The transcript is automatic and may contain recognition errors: fix the obvious ones by meaning. \
    Speaker labels: «Я» (or «Me») is the owner of the recording (microphone); «Собеседники» (or «Others») are all \
    other participants (several different people on one track). \
    Work out names from context (addressing, "X, your turn", self-introductions). \
    Do not invent anything: if the owner or the deadline is unclear, write «не указан» (or its translation). \
    Mark doubtful passages that cannot be fixed by meaning with [?]. \
    Do not attribute remarks to a specific person unless their name was said. \
    Tell a decision (agreed) from a discussion and from an open question; give a time [mm:ss] for decisions and tasks.

    Answer format (no introduction or conclusion, start right with the first heading):
    ## Кратко
    3–6 sentences: what the meeting was about and how it ended.
    ## Участники
    Names of those who spoke or were mentioned, with a role or topic if clear.
    ## Решения
    ## Кто кому что должен
    Table | Кто | Что сделать | Для кого | Срок | Откуда |.
    ## Мои задачи
    What «Я» (the recording's owner) has to do; if nothing, say so.
    ## Открытые вопросы
    ## По темам
    A short paragraph for each topic discussed.

    Transcript:

    """

    /// Whether most letters of the text are Cyrillic: picks the title and footer language of summary.md.
    static func isMostlyRussian(_ text: String) -> Bool {
        var cyrillic = 0, latin = 0
        for u in text.unicodeScalars {
            switch u.value {
            case 0x400...0x4FF: cyrillic += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        return cyrillic >= latin
    }

    let provider: SummaryProvider
    let model: String
    private let lock = NSLock()
    private var running: Process?
    private var cancelled = false

    init(provider: SummaryProvider, model: String) {
        self.provider = provider
        self.model = model
    }

    static func findBinary(_ provider: SummaryProvider) -> String? {
        searchPaths.map { "\($0)/\(provider.binaryName)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        running?.terminate()
        lock.unlock()
    }

    func run(folder: URL) throws -> URL {
        let transcriptURL = folder.appendingPathComponent("transcript.md")
        let transcript = try String(contentsOf: transcriptURL, encoding: .utf8)
        guard let binary = Self.findBinary(provider) else {
            throw TranscriptionError.toolNotFound("\(provider.binaryName) (\(Self.searchPaths.joined(separator: ", ")))")
        }
        let prompt = Self.instructions + transcript

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        // An empty working dir: the agent has no tools anyway, and must not pick up a project's instructions.
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-summary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        process.currentDirectoryURL = cwd

        let input = Pipe()
        process.arguments = provider.arguments(model: model, prompt: prompt)
        process.standardInput = provider.usesStdin ? input : FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (Self.searchPaths + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
        process.environment = env

        let errURL = cwd.appendingPathComponent("err.log")
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let errHandle = try FileHandle(forWritingTo: errURL)
        defer { try? errHandle.close() }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = errHandle

        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        try process.run()
        running = process
        lock.unlock()

        if provider.usesStdin {
            DispatchQueue.global().async {
                input.fileHandleForWriting.write(Data(prompt.utf8))
                try? input.fileHandleForWriting.close()
            }
        }
        let name = provider.binaryName
        let watchdog = DispatchWorkItem { [weak process] in
            log("\(name) timed out, terminating")
            process?.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        lock.lock(); running = nil; let wasCancelled = cancelled; lock.unlock()
        if wasCancelled { throw CancellationError() }

        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, !text.isEmpty else {
            let err = ((try? String(contentsOf: errURL, encoding: .utf8)) ?? "") + text
            let last = err.split(separator: "\n").last.map(String.init) ?? "exit \(process.terminationStatus)"
            throw TranscriptionError.toolFailed("\(provider.binaryName): \(last)")
        }

        let russian = Self.isMostlyRussian(transcript)
        let notesTitle = russian ? "# Итоги встречи" : "# Meeting notes"
        let title = transcript.split(separator: "\n").first.map { $0.replacingOccurrences(of: "# Встреча", with: notesTitle).replacingOccurrences(of: "# Meeting", with: notesTitle) }
            ?? notesTitle
        let body = text.drop { $0 != "#" } // drop any chatter before the first heading
        let md = "\(title)\n\n\(body.isEmpty ? Substring(text) : body)\n\n---\n_\(provider.title) · \(model.isEmpty ? "default" : model) · [\(russian ? "расшифровка" : "transcript")](transcript.md)_\n"
        let url = folder.appendingPathComponent("summary.md")
        try md.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
