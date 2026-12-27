import Foundation

/// Rewrites the line that started an agent into one that reopens its
/// conversation, so a wrapper command (a sandbox, say) and the flags typed
/// with it survive a restore. The process's own argv cannot serve: a
/// wrapper that `exec`s the agent leaves no trace there, and the agent
/// would come back outside its sandbox.
///
/// Only a line whose every word is understood is rewritten. The rest is
/// left to the caller, because a wrong guess runs something: a prompt
/// would be sent a second time, a `;` would take the flag for itself.
struct TerminalAgentCommandLine {
  /// Flags that take the next word as their value. A word after any other
  /// flag is read as a prompt, so a flag missing here costs the rewrite,
  /// never a repeated prompt.
  private let valueFlags: Set<String>
  /// Flags that start something a resume must not repeat, or that make it
  /// a run with no conversation on screen.
  private let refusedFlags: Set<String>
  private let name: String

  init(agent: TerminalAgentSession.Agent) {
    name = agent.rawValue
    switch agent {
    case .claude:
      valueFlags = [
        "--add-dir", "--agent", "--allowed-tools", "--allowedTools", "--append-system-prompt",
        "--autocompact", "--betas", "--debug-file", "--disallowed-tools", "--disallowedTools",
        "--effort", "--fallback-model", "--mcp-config", "--model", "--name", "-n",
        "--permission-mode", "--plugin-dir", "--plugin-url", "--setting-sources", "--settings",
        "--system-prompt", "--system-prompt-snapshot", "--tools",
      ]
      refusedFlags = [
        "--background", "--bg", "--cloud", "--desktop", "--fork-session", "--from-pr",
        "--no-session-persistence", "--print", "-p", "--session-id", "--teleport", "--tmux",
        "--worktree", "-w",
      ]
    case .freehand:
      valueFlags = ["--api-base", "--api-key-env", "--effort", "--model", "--provider"]
      refusedFlags = ["--fork", "--fork-session", "--json", "--print", "-p"]
    }
  }

  /// What a word may hold: nothing a shell expands, quotes or ends a
  /// command at, except a leading `~`, which it should expand again.
  private static let plainPunctuation = Set("-_./:=@%+,~")

  /// Splits `line` into words, or nil when the shell would read it as
  /// anything but words separated by blanks.
  private static func words(of line: String) -> [Substring]? {
    guard
      line.allSatisfy({ $0 == " " || $0.isLetter || $0.isNumber || plainPunctuation.contains($0) })
    else { return nil }
    return line.split(separator: " ")
  }

  /// Not an assignment, whose value may end in the same path component.
  private func isAgent(_ word: Substring) -> Bool {
    !word.contains("=") && (word == name || word.hasSuffix("/" + name))
  }

  /// Whether `line` runs the agent with nothing in front of it, so that
  /// reopening the conversation with the bare agent drops no wrapper.
  /// Anything that could hold a second command counts as a wrapper, even
  /// inside quotes. So does a path to the agent, which may be a script
  /// that puts the real one in a sandbox.
  func isBareAgent(_ line: String) -> Bool {
    !line.contains { ";&|`$(<>\n".contains($0) }
      && line.split(separator: " ").first.map(String.init) == name
  }

  /// `line` with any earlier resume flag replaced by one for `sessionID`,
  /// or nil when it cannot be rewritten safely. Starts with a space, which
  /// keeps it out of a shell history that ignores such lines.
  func resuming(_ sessionID: String, from line: String) -> String? {
    guard let words = Self.words(of: line), let start = words.firstIndex(where: isAgent) else {
      return nil
    }
    var kept = words[...start].map(String.init)
    var rest = words[(start + 1)...].map(String.init)[...]
    while let word = rest.popFirst() {
      let flag = String(word.prefix { $0 != "=" })
      // `--` and `-abc`: what follows, or what is packed inside, is not
      // worth parsing.
      guard flag.hasPrefix("-"), flag != "-", flag != "--",
        flag.hasPrefix("--") || word.count == 2, !refusedFlags.contains(flag)
      else { return nil }
      switch flag {
      case "--continue", "-c":
        continue
      case "--resume", "-r":
        if word == flag, let next = rest.first, !next.hasPrefix("-") { rest.removeFirst() }
      default:
        kept.append(word)
        guard word == flag, valueFlags.contains(flag) else { continue }
        guard let value = rest.popFirst() else { return nil }
        kept.append(value)
      }
    }
    return " " + (kept + ["--resume", sessionID]).joined(separator: " ")
  }
}
