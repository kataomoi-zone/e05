import Darwin
import Foundation
import Testing

@testable import E05Lib

private let claudeID = "11111111-1111-4111-8111-111111111111"
private let freehandID = "20261225-115827-07b65a"

@Suite("Terminal agent command line")
struct TerminalAgentCommandLineTests {
  private func resumed(_ line: String) -> String? {
    TerminalAgentCommandLine(agent: .claude).resuming("ID", from: line)
  }

  @Test(
    "wrapper and flags are kept, with one resume flag at the end",
    arguments: [
      ("claude", " claude --resume ID"),
      (" cage claude", " cage claude --resume ID"),
      ("cage -allow ~/w claude --model opus", " cage -allow ~/w claude --model opus --resume ID"),
      ("A=1 ~/bin/claude --model=x --verbose", " A=1 ~/bin/claude --model=x --verbose --resume ID"),
      ("ROOT=~/src/claude cage claude", " ROOT=~/src/claude cage claude --resume ID"),
      // Restored before: the flag is replaced, not stacked.
      (" cage claude --resume OLD", " cage claude --resume ID"),
      ("claude --resume=OLD --verbose", " claude --verbose --resume ID"),
      ("claude -r --verbose", " claude --verbose --resume ID"),
      ("claude -c", " claude --resume ID"),
    ])
  func rewrites(line: String, expected: String) {
    #expect(resumed(line) == expected)
  }

  @Test(
    "a line that would run something else is refused",
    arguments: [
      // A prompt, which would be sent again.
      "claude fix", "claude --verbose fix", "claude --model opus fix", "claude --resume OLD fix",
      "claude 'fix it'", "claude -- fix",
      // Not one plain command.
      "cd a && claude", "claude; ls", "claude | cat", "claude $X", "claude *", "claude # x",
      "claude\nls", "claude `x`", "claude > out", "(claude)",
      // Starts something new, or nothing on screen.
      "claude -w", "claude --worktree=x", "claude --fork-session -c", "claude -p", "claude -pc",
      "claude --session-id X",
      // Incomplete, or no agent.
      "claude --model", "cc", "claudette", "",
    ])
  func refuses(line: String) {
    #expect(resumed(line) == nil)
  }
}

@Suite("Terminal agent resume from its command line")
struct TerminalAgentResumeTests {
  private func claude(_ line: String?) -> TerminalAgentSession {
    TerminalAgentSession(agent: "claude", sessionID: claudeID, commandLine: line)!
  }

  @Test("the line that started the agent wins over the template")
  func commandLineWinsOverTemplate() {
    #expect(
      claude("cage claude").resumeCommand(template: "nono claude -r {session}")
        == " cage claude --resume \(claudeID)")
  }

  @Test("a line that cannot be rewritten falls back to a set template")
  func unusableLineUsesTemplate() {
    #expect(
      claude("cage claude fix").resumeCommand(template: "cage claude -r {session}")
        == "cage claude -r \(claudeID)")
  }

  /// A bare agent, as in the default, is fine for a line that ran it bare, but
  /// it would take one that ran in a sandbox out of it.
  @Test("a bare command never stands in for a line with a wrapper")
  func defaultNeverDropsWrapper() {
    #expect(
      claude("claude 'fix it'").resumeCommand(template: nil) == "claude --resume \(claudeID)")
    for line in [
      "cage claude 'fix it'", "claude update && cage claude", "claude -v; cage claude",
      "ROOT=~/src/claude cage claude fix", "CLAUDE_CONFIG_DIR=~/x/claude claude fix",
      // A path may lead to a script that sandboxes the real one.
      "~/sandbox/claude 'fix it'",
      // The shell reports lines, but had none for this agent.
      "",
    ] {
      // Setting the bare agent with a space or a flag names no wrapper either.
      for template in [nil, " claude --verbose --resume {session}"] {
        #expect(claude(line).resumeCommand(template: template) == nil, "\(line)")
      }
    }
  }

  @Test("a shell that reports no lines gets the default")
  func noIntegrationUsesDefault() {
    #expect(claude(nil).resumeCommand(template: nil) == "claude --resume \(claudeID)")
  }

  @Test("freehand accepts its own id shape and resumes only from its own line")
  func freehand() throws {
    #expect(TerminalAgentSession(agent: "freehand", sessionID: claudeID) == nil)
    #expect(TerminalAgentSession(agent: "freehand", sessionID: "\(freehandID); ls") == nil)
    #expect(TerminalAgentSession(agent: "claude", sessionID: freehandID) == nil)

    var session = try #require(TerminalAgentSession(agent: "freehand", sessionID: freehandID))
    #expect(session.resumeCommand(template: "claude --resume {session}") == nil)
    session.commandLine = "cage freehand --effort high -c"
    #expect(
      session.resumeCommand(template: nil)
        == " cage freehand --effort high --resume \(freehandID)")
  }

  /// `/clear` after a ^Z and `fg`, when the shell's line is `fg`, or `fg
  /// %claude`, which it reports. Its end and start can land in either order.
  @Test("a process keeps the line it was started with")
  func processKeepsFirstLine() {
    var tracker = TerminalAgentTracker()
    tracker.record(.start, session: claude("cage claude"), pid: 300)
    tracker.record(.end, session: claude(nil), pid: 300)
    let parents: [pid_t: pid_t] = [300: 200, 200: 100]
    for line in ["", "fg %claude"] {
      tracker.forgetExited(parent: { parents[$0] })
      tracker.record(.start, session: claude(line), pid: 300)
      #expect(tracker.resumable(root: 100, parent: { parents[$0] }) == claude("cage claude"))
    }
  }

  @Test("a reused pid does not inherit the line of the process before it")
  func reusedPID() {
    var tracker = TerminalAgentTracker()
    tracker.record(.start, session: claude("claude"), pid: 300)
    tracker.forgetExited(parent: { _ in nil })
    tracker.record(.start, session: claude(""), pid: 300)
    let parents: [pid_t: pid_t] = [300: 200, 200: 100]
    #expect(tracker.resumable(root: 100, parent: { parents[$0] }) == claude(""))
  }
}

@Suite("Terminal shell key")
struct TerminalShellKeyTests {
  /// Runs `body` with a key and the text its file holds.
  private func withKey(_ body: (inout TerminalShellKey, String) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("e05-key-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    var key = try #require(TerminalShellKey(directory: directory))
    let text = try String(contentsOf: key.file, encoding: .utf8)
    try body(&key, text.trimmingCharacters(in: .newlines))
  }

  @Test("a shell that took the key is believed, before and after its prompt")
  func takenKey() throws {
    try withKey { key, text in
      try FileManager.default.removeItem(at: key.file)
      #expect(key.isHeldByShell && key.accepts(text))
      key.promptReached()
      #expect(key.isHeldByShell && key.accepts(text))
      #expect(!key.accepts("") && !key.accepts("other"))
    }
  }

  /// A program in a shell without the integration can read the file too.
  @Test("a key left in its file is worth nothing, then or later")
  func leftKey() throws {
    try withKey { key, text in
      #expect(!key.isHeldByShell && !key.accepts(text))
      key.promptReached()
      #expect(!FileManager.default.fileExists(atPath: key.file.path))
      #expect(!key.isHeldByShell && !key.accepts(text))
    }
  }

  @Test("only the user can read the file")
  func permissions() throws {
    try withKey { key, _ in
      let attributes = try FileManager.default.attributesOfItem(atPath: key.file.path)
      #expect(attributes[.posixPermissions] as? Int == 0o600)
    }
  }
}
