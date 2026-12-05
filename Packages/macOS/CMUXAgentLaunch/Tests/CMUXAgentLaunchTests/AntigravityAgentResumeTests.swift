import CMUXAgentLaunch
import Testing

@Suite("Antigravity agent resume")
struct AntigravityAgentResumeTests {
    private static let sessionID = "c256b1aa-0120-44f7-b6b6-37253e7eec58"
    private static let agy = "/Users/example/.local/bin/agy"

    private func resume(_ tail: [String]) -> [String]? {
        AgentResumeArgv().registeredBuiltInKind(
            kind: .antigravity,
            sessionId: Self.sessionID,
            executablePath: Self.agy,
            arguments: [Self.agy] + tail
        )
    }

    private static let expected = [
        agy,
        "--conversation", sessionID,
        "--dangerously-skip-permissions",
        "--model", "gemini-4-neon-xhigh",
        "--add-dir", "/tmp/x",
    ]

    @Test("Restore keeps the --model value captured from the agy shell function")
    func keepsModelValue() {
        #expect(resume([
            "--dangerously-skip-permissions",
            "--model", "gemini-4-neon-xhigh",
            "--add-dir", "/tmp/x",
            "-i", "Read and follow brief",
        ]) == Self.expected)
    }

    @Test("Restore keeps the inline --model= form")
    func keepsInlineModelValue() {
        #expect(resume([
            "--dangerously-skip-permissions",
            "--model=gemini-4-neon-xhigh",
            "--add-dir", "/tmp/x",
            "-i", "Read and follow brief",
        ]) == [
            Self.agy,
            "--conversation", Self.sessionID,
            "--dangerously-skip-permissions",
            "--model=gemini-4-neon-xhigh",
            "--add-dir", "/tmp/x",
        ])
    }

    @Test("--sandbox is a boolean and does not swallow the following flag")
    func sandboxIsBoolean() {
        #expect(resume([
            "--sandbox",
            "--dangerously-skip-permissions",
            "--model", "gemini-4-neon-xhigh",
            "--add-dir", "/tmp/x",
        ]) == [
            Self.agy,
            "--conversation", Self.sessionID,
            "--sandbox",
            "--dangerously-skip-permissions",
            "--model", "gemini-4-neon-xhigh",
            "--add-dir", "/tmp/x",
        ])
    }

    @Test("Stale -r/--resume conversation selectors are dropped", arguments: [
        ["-r", "old-conversation"],
        ["--resume", "old-conversation"],
        ["--resume=old-conversation"],
        ["-r=old-conversation"],
    ])
    func dropsResumeAliases(selector: [String]) {
        #expect(resume(selector + [
            "--dangerously-skip-permissions",
            "--model", "gemini-4-neon-xhigh",
            "--add-dir", "/tmp/x",
            "-i", "Read and follow brief",
        ]) == Self.expected)
    }

    @Test("Value-taking agy flags keep their values", arguments: [
        "--agent", "--effort", "--mode", "--project", "--settings",
    ])
    func keepsValueFlags(flag: String) {
        #expect(resume([flag, "value", "--model", "gemini-4-neon-xhigh"]) == [
            Self.agy,
            "--conversation", Self.sessionID,
            flag, "value",
            "--model", "gemini-4-neon-xhigh",
        ])
    }
}
