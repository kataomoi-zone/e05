/// Three-state machine that governs the URL bar's visibility on a
/// single pane.
///
/// Each `PaneModel` owns its own state, but visibility actually
/// resolves on two axes: the window-global ``URLBarVisibilityPreset``,
/// and a per-pane "peek" reveal driven by hovering the focused pane's
/// top edge. `always` pins every pane to `.pinned`; with `autoHide`, a
/// hover promotes only the focused pane to `.peek`, which collapses
/// back to `.hidden` once the cursor leaves or a navigation lands;
/// `off` keeps every pane `.hidden`. Peek and pinned never coexist on
/// the same pane — peek is a no-op while the bar is pinned.
public enum URLBarHoverState: Equatable, Sendable {
  /// Fully hidden. The pane content uses its full height.
  case hidden
  /// Temporary reveal driven by a hover on the focused pane while the
  /// bar auto-hides. Collapses back to `.hidden` when the
  /// cursor leaves or a navigation lands.
  case peek
  /// Reveal driven by the `always` visibility. All panes share this
  /// state while it holds; leaving it snaps every pane back to
  /// `.hidden`.
  case pinned

  /// Whether the bar should be visible on-screen.
  public var isRevealed: Bool { self != .hidden }

  /// Whether the bar's visibility is locked open window-wide. Peek is
  /// short-lived and self-collapses; pinned outlives focus changes.
  public var isPinned: Bool { self == .pinned }
}
