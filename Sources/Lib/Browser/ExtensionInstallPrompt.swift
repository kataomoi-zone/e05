import AppKit
import WebKit

/// What an admitted extension gets. `ExtensionController.activate`
/// grants the required and optional permissions and every requested
/// site in one go, so the prompt lists all of it.
@MainActor
struct ExtensionAccess {
  let permissions: Set<String>
  let sites: [WKWebExtension.MatchPattern]

  /// Whether this asks for a permission or a site that `old` was not
  /// granted, so an update with it must be asked about again.
  func asksForMore(than old: ExtensionAccess) -> Bool {
    !permissions.isSubset(of: old.permissions)
      || sites.contains { new in !old.sites.contains { $0.matches(new) } }
  }

  /// The prompt's body: sites first, as Chrome puts them, then the
  /// API permissions by their manifest names.
  var summary: String {
    var lines: [String] = []
    if sites.contains(where: { $0.matchesAllURLs || $0.host == "*" }) {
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

extension ExtensionAccess {
  init(_ ext: WKWebExtension) {
    var permissions = Set(
      ext.requestedPermissions.union(ext.optionalPermissions).map(\.rawValue))
    // WebKit leaves out the permissions it does not know, and this is one
    // that `DelegateProxy` acts on.
    let declared = ["permissions", "optional_permissions"].flatMap {
      ext.manifest[$0] as? [Any] ?? []
    }
    if declared.contains(where: { $0 as? String == "clipboardRead" }) {
      permissions.insert("clipboardRead")
    }
    self.init(permissions: permissions, sites: Array(ext.allRequestedMatchPatterns))
  }
}

/// The sheet that asks before an extension is added, or updated to a
/// version that asks for more.
@MainActor
enum ExtensionInstallPrompt {
  static func ask(_ ext: WKWebExtension, isUpdate: Bool = false, in window: NSWindow) async -> Bool
  {
    let alert = NSAlert()
    let name = ext.displayName ?? "this extension"
    let summary = ExtensionAccess(ext).summary
    if isUpdate {
      alert.messageText = "Update “\(name)”?"
      alert.informativeText = "The new version asks for more access.\n\n" + summary
    } else {
      alert.messageText = "Add “\(name)”?"
      alert.informativeText = summary
    }
    if let icon = ext.icon(for: NSSize(width: 64, height: 64)) { alert.icon = icon }
    alert.addButton(withTitle: isUpdate ? "Update" : "Add Extension")
    alert.addButton(withTitle: "Cancel")
    return await withCheckedContinuation { continuation in
      alert.beginSheetModal(for: window) { response in
        continuation.resume(returning: response == .alertFirstButtonReturn)
      }
    }
  }
}
