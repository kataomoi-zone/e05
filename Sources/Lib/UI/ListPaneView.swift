import AppKit

/// Native page for one of the browser's stores (`e05://history`,
/// `e05://bookmarks`, `e05://downloads`): the store's list on the pane
/// surface, held to a readable width in the middle of a wide pane. The
/// host wires the list's callbacks, since what a row opens depends on
/// the workspace the page sits in.
@MainActor
public final class ListPaneView: NSView {
  public let page: PaneAddress.ListPage

  /// Exactly one of these is set, the one `page` names.
  let historyList: HistoryListView?
  let bookmarksList: BookmarksListView?
  let downloadsList: DownloadsListView?

  /// Wider rows only stretch the gap between a title and its actions.
  private static let maximumListWidth: CGFloat = 720

  public init(page: PaneAddress.ListPage) {
    self.page = page
    historyList = page == .history ? HistoryListView(history: .shared) : nil
    bookmarksList = page == .bookmarks ? BookmarksListView(bookmarks: .shared) : nil
    downloadsList = page == .downloads ? DownloadsListView(manager: .shared) : nil
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = AppColors.paneSurface.cgColor(under: effectiveAppearance)

    let list: NSView = historyList ?? bookmarksList ?? downloadsList!
    addSubview(list)
    let fill = list.widthAnchor.constraint(equalTo: widthAnchor, constant: -16)
    fill.priority = .defaultHigh
    NSLayoutConstraint.activate([
      list.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      list.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
      list.centerXAnchor.constraint(equalTo: centerXAnchor),
      list.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maximumListWidth),
      list.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
      fill,
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    layer?.backgroundColor = AppColors.paneSurface.cgColor(under: effectiveAppearance)
  }

  /// Fired when the list takes keyboard focus, so the host can move
  /// focus onto this pane, as the other pane views' `onFocusChanged`.
  public var onFocusChanged: (() -> Void)? {
    didSet {
      historyList?.onFocusChanged = onFocusChanged
      bookmarksList?.onFocusChanged = onFocusChanged
      downloadsList?.onFocusChanged = onFocusChanged
    }
  }

  var keyboardFocusTarget: NSView {
    historyList?.keyboardFocusTarget ?? bookmarksList?.keyboardFocusTarget
      ?? downloadsList!.keyboardFocusTarget
  }

  /// A click on the margins beside the list focuses the pane too.
  public override func mouseDown(with _: NSEvent) {
    window?.makeFirstResponder(keyboardFocusTarget)
  }
}

/// Tells its page when it takes keyboard focus, so a click on a row
/// focuses the pane, as `FinderTableView` does.
final class FocusReportingTableView: NSTableView {
  var onFocus: (() -> Void)?

  override func becomeFirstResponder() -> Bool {
    let result = super.becomeFirstResponder()
    if result { onFocus?() }
    return result
  }
}

/// `FocusReportingTableView` for the bookmarks tree.
final class FocusReportingOutlineView: NSOutlineView {
  var onFocus: (() -> Void)?

  override func becomeFirstResponder() -> Bool {
    let result = super.becomeFirstResponder()
    if result { onFocus?() }
    return result
  }
}
