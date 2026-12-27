import Foundation

/// Proves that a command line reported for a pane came from the pane's own
/// shell. The line is typed again on the next launch, outside whatever
/// sandbox the agent ran in, and a sandboxed program can reach the control
/// socket like any other, so its word for the line must not count. Its
/// place in the process tree proves nothing either: a wrapper that `exec`s
/// leaves the program a direct child of the shell.
///
/// The shell integration reads the key from a file and deletes it before
/// the first prompt, and never exports it. An environment variable would
/// not do: a process's initial environment stays readable to others.
struct TerminalShellKey {
  static let defaultDirectory = E05Paths.default.dataDir
    .appendingPathComponent("shell-keys", isDirectory: true)

  let file: URL
  private var value: String?

  /// `nil` when the file cannot be written.
  init?(directory: URL) {
    let value = UUID().uuidString
    file = directory.appendingPathComponent("\(UUID().uuidString).key")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard
      FileManager.default.createFile(
        atPath: file.path, contents: Data("\(value)\n".utf8),
        attributes: [.posixPermissions: 0o600])
    else { return nil }
    self.value = value
  }

  /// Whether the shell took the key, and so reports the lines it runs. As
  /// long as the file is there any program may have read it.
  var isHeldByShell: Bool {
    value != nil && !FileManager.default.fileExists(atPath: file.path)
  }

  func accepts(_ key: String) -> Bool {
    isHeldByShell && key == value
  }

  /// The shell is at its first prompt. One that has not taken the key by
  /// now has no integration of ours, and never will.
  mutating func promptReached() {
    guard !isHeldByShell else { return }
    discard()
  }

  mutating func discard() {
    value = nil
    try? FileManager.default.removeItem(at: file)
  }
}
