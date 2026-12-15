import AppKit
import WebKit

/// What an admitted extension gets. `ExtensionController.activate`
/// grants the required and optional permissions and every requested
/// site in one go, so the prompt lists all of it.
@MainActor
struct ExtensionAccess {
  let permissions: Set<String>
  let sites: [WKWebExtension.MatchPattern]

  init(permissions: Set<String>, sites: [WKWebExtension.MatchPattern]) {
    self.permissions = permissions
    self.sites = sites
  }

  init(_ ext: WKWebExtension) {
    self.init(
      permissions: Set(ext.requestedPermissions.union(ext.optionalPermissions).map(\.rawValue)),
      sites: Array(ext.allRequestedMatchPatterns))
  }

  /// The prompt's body: sites first, as Chrome puts them, then the
  /// API permissions by their manifest names.
  var summary: String {
    var lines: [String] = []
    if sites.contains(where: { $0.matchesAllHosts }) {
      lines.append("Read and change your data on all websites")
    } else if !sites.isEmpty {
      let hosts = Array(Set(sites.compactMap { $0.host })).sorted()
      let shown = hosts.prefix(5).joined(separator: ", ")
      let more = hosts.count > 5 ? " and \(hosts.count - 5) more" : ""
      lines.append("Read and change your data on \(shown)\(more)")
    }
    if !permissions.isEmpty {
      lines.append("Use \(permissions.sorted().joined(separator: ", "))")
    }
    guard !lines.isEmpty else { return "It asks for no special access." }
    return "It will be able to:\n" + lines.map { "• " + $0 }.joined(separator: "\n")
  }
}

extension WKWebExtension.MatchPattern {
  fileprivate var matchesAllHosts: Bool { matchesAllURLs || host == "*" }
}

/// The sheet that asks before an extension is added.
@MainActor
enum ExtensionInstallPrompt {
  static func ask(_ ext: WKWebExtension, in window: NSWindow) async -> Bool {
    let alert = NSAlert()
    alert.messageText = "Add “\(ext.displayName ?? "this extension")”?"
    alert.informativeText = ExtensionAccess(ext).summary
    if let icon = ext.icon(for: NSSize(width: 64, height: 64)) { alert.icon = icon }
    alert.addButton(withTitle: "Add Extension")
    alert.addButton(withTitle: "Cancel")
    return await withCheckedContinuation { continuation in
      alert.beginSheetModal(for: window) { response in
        continuation.resume(returning: response == .alertFirstButtonReturn)
      }
    }
  }
}
