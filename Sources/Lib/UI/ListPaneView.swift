import AppKit

/// Native page for one of the browser's stores (`e05://history`,
/// `e05://bookmarks`, `e05://downloads`): a title and a search field
/// over the store's list, held to a readable width in the middle of a
/// wide pane. The host wires the list's callbacks, since what a row
/// opens depends on the workspace the page sits in.
@MainActor
public final class ListPaneView: NSView {
  public let page: PaneAddress.ListPage

  /// Exactly one of these is set, the one `page` names.
  let historyList: HistoryListView?
  let bookmarksList: BookmarksListView?
  let downloadsList: DownloadsListView?

  private let titleLabel = NSTextField(labelWithString: "")
  let searchField = FocusReportingSearchField()

  /// Wider rows only stretch the gap between a title and its address.
  private static let maximumContentWidth: CGFloat = 720
  /// Room beside the content in a pane narrower than the maximum.
  private static let gutter: CGFloat = 20

  public convenience init(page: PaneAddress.ListPage) {
    switch page {
    case .history: self.init(history: .shared)
    case .bookmarks: self.init(bookmarks: .shared)
    case .downloads: self.init(downloads: .shared)
    }
  }

  /// The page of whichever store is given; one of them must be.
  init(
    history: BrowsingHistory? = nil, bookmarks: Bookmarks? = nil,
    downloads: DownloadsManager? = nil
  ) {
    historyList = history.map { HistoryListView(history: $0) }
    bookmarksList = bookmarks.map { BookmarksListView(bookmarks: $0) }
    downloadsList = downloads.map { DownloadsListView(manager: $0) }
    page = history != nil ? .history : bookmarks != nil ? .bookmarks : .downloads
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = AppColors.paneSurface.cgColor(under: effectiveAppearance)

    titleLabel.stringValue = page.title
    titleLabel.font = .systemFont(ofSize: 22, weight: .semibold)
    titleLabel.textColor = .labelColor
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    searchField.placeholderString = "Search \(page.title)"
    searchField.controlSize = .large
    searchField.font = .systemFont(ofSize: 13)
    // Every keystroke and the clear button filter the list live, not
    // only Return.
    searchField.sendsSearchStringImmediately = true
    searchField.sendsWholeSearchString = false
    searchField.target = self
    searchField.action = #selector(searchChanged)
    searchField.translatesAutoresizingMaskIntoConstraints = false

    let list: NSView = historyList ?? bookmarksList ?? downloadsList!
    for view in [titleLabel, searchField, list] { addSubview(view) }

    let content = NSLayoutGuide()
    addLayoutGuide(content)
    let fill = content.widthAnchor.constraint(equalTo: widthAnchor, constant: -2 * Self.gutter)
    fill.priority = .defaultHigh
    NSLayoutConstraint.activate([
      content.topAnchor.constraint(equalTo: topAnchor),
      content.bottomAnchor.constraint(equalTo: bottomAnchor),
      content.centerXAnchor.constraint(equalTo: centerXAnchor),
      content.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maximumContentWidth),
      content.widthAnchor.constraint(
        lessThanOrEqualTo: widthAnchor, constant: -2 * Self.gutter),
      fill,

      // Lined up with the rows' icons, which sit 8pt into the list.
      titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 40),
      titleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
      titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor),

      searchField.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 14),
      searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      searchField.trailingAnchor.constraint(equalTo: content.trailingAnchor),

      list.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
      list.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      list.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    layer?.backgroundColor = AppColors.paneSurface.cgColor(under: effectiveAppearance)
  }

  @objc private func searchChanged() {
    let query = searchField.stringValue
    historyList?.query = query
    bookmarksList?.query = query
    downloadsList?.query = query
  }

  /// Fired when the page takes keyboard focus, in its search field or
  /// its list, so the host can move focus onto this pane, as the other
  /// pane views' `onFocusChanged`.
  public var onFocusChanged: (() -> Void)? {
    didSet {
      searchField.onFocus = { [weak self] in self?.focused(self?.searchField) }
      let list: (() -> Void)? = { [weak self] in self?.focused(self?.list) }
      historyList?.onFocusChanged = list
      bookmarksList?.onFocusChanged = list
      downloadsList?.onFocusChanged = list
    }
  }

  /// The list's table, the view that takes focus for it.
  private var list: NSView? {
    historyList?.tableView ?? bookmarksList?.outlineView ?? downloadsList?.tableView
  }

  private func focused(_ view: NSView?) {
    if let view { keyboardFocusTarget = view }
    onFocusChanged?()
  }

  /// The search field at first: a page is opened to look something up,
  /// and the rows answer the mouse. Then whichever of the two last took
  /// focus, since focusing the pane makes this the first responder: a
  /// click on a row keeps the focus on the list it landed in.
  private(set) lazy var keyboardFocusTarget: NSView = searchField

  /// A click on the margins around the list focuses the pane too.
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

/// `FocusReportingTableView` for a page's search field.
final class FocusReportingSearchField: NSSearchField {
  var onFocus: (() -> Void)?

  override func becomeFirstResponder() -> Bool {
    let result = super.becomeFirstResponder()
    if result { onFocus?() }
    return result
  }
}
