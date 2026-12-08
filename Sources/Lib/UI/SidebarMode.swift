/// Content mode of the sidebar's mutable top area. Each mode maps to
/// a dedicated view slot in the overlay — `.tabs` shows the worklane
/// tree, `.extensions` the extensions list. History, bookmarks and
/// downloads are pages of their own (``PaneAddress/ListPage``).
///
/// `allCases` order defines the visual row order in the places section.
enum SidebarMode: CaseIterable {
  case tabs
  case extensions

  var title: String {
    switch self {
    case .tabs: return "Tabs"
    case .extensions: return "Extensions"
    }
  }

  /// SF Symbol used as the row icon in the places section.
  var symbolName: String {
    switch self {
    case .tabs: return "text.rectangle"
    case .extensions: return "puzzlepiece.extension"
    }
  }
}
