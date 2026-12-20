import Foundation

/// When a pane shows its URL bar. Resolves through
/// ``E05Preferences/urlBarVisibility``.
///
/// - ``always`` — every pane shows its bar.
/// - ``autoHide`` — the bar stays hidden until the pointer rests on the
///   focused pane's top edge. The default.
/// - ``off`` — no pane shows a bar, not even on hover. The address is
///   still typed in the floating bar (⌘L).
public enum URLBarVisibilityPreset: String, CaseIterable, Identifiable, Sendable {
  case always
  case autoHide
  case off

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .always: "Always"
    case .autoHide: "Auto-hide"
    case .off: "Off"
    }
  }

  /// The preset `identifier` names, or ``autoHide`` when it names none.
  public static func resolve(_ identifier: String?) -> URLBarVisibilityPreset {
    identifier.flatMap(URLBarVisibilityPreset.init(rawValue:)) ?? .autoHide
  }

  /// The setting to write so the bar keeps showing as it did, or nil
  /// when `identifier` already holds a choice. Before this setting the
  /// bar was pinned or not by a toggle saved with the session.
  public static func carriedOver(
    _ identifier: String?, sessionPinned: Bool
  ) -> String? {
    guard identifier == nil else { return nil }
    return (sessionPinned ? URLBarVisibilityPreset.always : .autoHide).rawValue
  }
}
