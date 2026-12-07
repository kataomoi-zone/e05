import AppKit

/// Browsing history list on the `e05://history` page: the pages most
/// recently visited, one row each, under a header per day. Follows the
/// shared `BrowsingHistory` store while on screen, so visits from any
/// browser pane and deletions made elsewhere show without a manual
/// reload.
@MainActor
final class HistoryListView: NSView {
  /// Fired on single click. UX policy: always open in a new browser
  /// column in the current workspace.
  var onOpen: ((String) -> Void)?

  /// Fired on Cmd+click. UX policy: always open in a newly created
  /// workspace whose only pane is the entry's browser pane (the
  /// container seeds it via `createWorkspace(initialAddress:)`).
  var onOpenInNewWorkspace: ((String) -> Void)?

  /// Words the listed pages must contain, in the URL or the title.
  var query = "" {
    didSet { if query != oldValue { reload() } }
  }

  private enum Item {
    case day(String)
    case entry(BrowsingHistory.Entry)
  }

  private let history: BrowsingHistory
  private var listenerToken: BrowsingHistoryListenerToken?
  private let scrollView = NSScrollView()
  let tableView = FocusReportingTableView()
  private let emptyView = ListPageEmptyView()
  private var items: [Item] = []
  nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?
  nonisolated(unsafe) private var faviconObserver: NSObjectProtocol?

  /// Cap on rows loaded into the list. Older pages are reached by
  /// searching, which queries the whole store.
  private static let rowLimit = 500

  /// Fired when the list takes keyboard focus, a click on a row
  /// included, so the host can focus the pane.
  var onFocusChanged: (() -> Void)? {
    get { tableView.onFocus }
    set { tableView.onFocus = newValue }
  }

  init(history: BrowsingHistory) {
    self.history = history
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    setupLayout()
    // Re-render every cell when a favicon fetch settles so rows
    // showing the `globe` placeholder for the newly-cached host
    // upgrade in place. Row count is capped at `rowLimit` so a
    // single reloadData stays inexpensive.
    faviconObserver = NotificationCenter.default.addObserver(
      forName: FaviconCache.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.tableView.reloadData() }
    }
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  /// The store is followed only while the list is in a window: a page
  /// comes and goes with its pane, and a listener left behind by each
  /// one would pile up in the process-lifetime store. Coming back
  /// reloads what changed while away.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      if let token = listenerToken { history.removeListener(token) }
      listenerToken = nil
    } else if listenerToken == nil {
      reload()
      listenerToken = history.addListener { [weak self] in self?.reload() }
    }
  }

  deinit {
    // Block-based observers keep their closure retained inside
    // NotificationCenter until the token is passed to
    // `removeObserver`, so a `[weak self]` capture alone does not
    // free the subscription.
    if let token = scrollObserver {
      NotificationCenter.default.removeObserver(token)
    }
    if let token = faviconObserver {
      NotificationCenter.default.removeObserver(token)
    }
  }

  private func setupLayout() {
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history"))
    column.resizingMask = .autoresizingMask
    tableView.addTableColumn(column)
    tableView.headerView = nil
    tableView.backgroundColor = .clear
    tableView.intercellSpacing = .zero
    tableView.selectionHighlightStyle = .regular
    tableView.allowsMultipleSelection = false
    tableView.style = .plain
    tableView.target = self
    tableView.action = #selector(handleClick)
    tableView.dataSource = self
    tableView.delegate = self
    let menu = NSMenu()
    menu.delegate = self
    tableView.menu = menu
    scrollView.documentView = tableView
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scrollView)
    addSubview(emptyView)

    // The hover highlight relies on NSTrackingArea with
    // `.inVisibleRect`, which doesn't deliver `mouseExited` when a
    // hovered row scrolls out from under a stationary cursor. Watch
    // the clip view's bounds change (fired continuously during both
    // trackpad inertia and wheel scrolls) and drop the highlight, and
    // with it the row's delete button, whenever the list scrolls.
    scrollView.contentView.postsBoundsChangedNotifications = true
    scrollObserver = NotificationCenter.default.addObserver(
      forName: NSView.boundsDidChangeNotification,
      object: scrollView.contentView,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.tableView.deselectAll(nil) }
    }

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
      emptyView.topAnchor.constraint(equalTo: topAnchor),
      emptyView.leadingAnchor.constraint(equalTo: leadingAnchor),
      emptyView.trailingAnchor.constraint(equalTo: trailingAnchor),
      emptyView.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  private func reload() {
    let entries = history.search(query: query, limit: Self.rowLimit)
    items = Self.grouped(entries)
    tableView.reloadData()
    let symbol = PaneAddress.ListPage.history.symbolName
    if !entries.isEmpty {
      emptyView.show(nil, symbol: symbol)
    } else if query.allSatisfy(\.isWhitespace) {
      emptyView.show("Pages you visit show up here", symbol: symbol)
    } else {
      emptyView.show("No pages match “\(query)”", symbol: "magnifyingglass")
    }
  }

  /// Entries under a header for each calendar day they fall on.
  private static func grouped(_ entries: [BrowsingHistory.Entry]) -> [Item] {
    var items: [Item] = []
    var currentDay: Date?
    for entry in entries {
      let day = Calendar.current.startOfDay(for: entry.visitedAt)
      if day != currentDay {
        currentDay = day
        items.append(.day(dayTitle(for: day)))
      }
      items.append(.entry(entry))
    }
    return items
  }

  private static func dayTitle(for day: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(day) { return "Today" }
    if calendar.isDateInYesterday(day) { return "Yesterday" }
    let formatter = DateFormatter()
    let sameYear = calendar.isDate(day, equalTo: Date(), toGranularity: .year)
    formatter.setLocalizedDateFormatFromTemplate(sameYear ? "EEEEMMMMd" : "EEEEMMMMdy")
    return formatter.string(from: day)
  }

  private func entry(at row: Int) -> BrowsingHistory.Entry? {
    guard items.indices.contains(row), case .entry(let entry) = items[row] else { return nil }
    return entry
  }

  @objc private func handleClick() {
    guard let entry = entry(at: tableView.clickedRow) else { return }
    if NSApp.currentEvent?.modifierFlags.contains(.command) ?? false {
      onOpenInNewWorkspace?(entry.url)
    } else {
      onOpen?(entry.url)
    }
  }
}

// MARK: - NSTableViewDataSource

extension HistoryListView: NSTableViewDataSource {
  func numberOfRows(in _: NSTableView) -> Int { items.count }
}

// MARK: - NSTableViewDelegate

extension HistoryListView: NSTableViewDelegate {
  func tableView(
    _ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int
  ) -> NSView? {
    switch items[row] {
    case .day(let title):
      let identifier = NSUserInterfaceItemIdentifier("HistoryDay")
      let cell =
        tableView.makeView(withIdentifier: identifier, owner: self)
        as? ListPageSectionCellView ?? ListPageSectionCellView(identifier: identifier)
      cell.title = title
      return cell
    case .entry(let entry):
      let identifier = NSUserInterfaceItemIdentifier("HistoryEntry")
      let cell =
        tableView.makeView(withIdentifier: identifier, owner: self)
        as? HistoryListCellView ?? HistoryListCellView(identifier: identifier)
      cell.configure(with: entry)
      cell.onDelete = { [weak self] id in self?.history.delete(id: id) }
      return cell
    }
  }

  func tableView(_: NSTableView, isGroupRow row: Int) -> Bool {
    if case .day = items[row] { return true }
    return false
  }

  func tableView(_: NSTableView, heightOfRow row: Int) -> CGFloat {
    if case .day = items[row] { return ListPageStyle.sectionHeight }
    return ListPageStyle.rowHeight
  }

  func tableView(_: NSTableView, shouldSelectRow row: Int) -> Bool {
    entry(at: row) != nil
  }

  func tableView(_: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    if case .day = items[row] { return ListPageSectionRowView() }
    return ListPageRowView()
  }
}

// MARK: - Context menu

extension HistoryListView: NSMenuDelegate {
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    guard let entry = entry(at: tableView.clickedRow) else { return }
    let items: [(String, Selector)?] = [
      ("Open", #selector(menuOpen)),
      ("Open in New Workspace", #selector(menuOpenInNew)),
      nil,
      ("Copy URL", #selector(menuCopyURL)),
      nil,
      ("Delete", #selector(menuDelete)),
    ]
    for item in items {
      guard let (title, action) = item else {
        menu.addItem(.separator())
        continue
      }
      let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
      menuItem.target = self
      menuItem.representedObject = entry.url
      menuItem.tag = Int(entry.id)
      menu.addItem(menuItem)
    }
  }

  @objc private func menuOpen(_ sender: NSMenuItem) {
    if let url = sender.representedObject as? String { onOpen?(url) }
  }

  @objc private func menuOpenInNew(_ sender: NSMenuItem) {
    if let url = sender.representedObject as? String { onOpenInNewWorkspace?(url) }
  }

  @objc private func menuCopyURL(_ sender: NSMenuItem) {
    guard let url = sender.representedObject as? String else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url, forType: .string)
  }

  @objc private func menuDelete(_ sender: NSMenuItem) {
    history.delete(id: Int64(sender.tag))
  }
}

// MARK: - Cell

/// Page row: favicon, title, host and the time of the visit, which a
/// delete button takes the place of on hover.
private final class HistoryListCellView: ListPageItemCellView {
  private static let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.timeStyle = .short
    f.dateStyle = .none
    return f
  }()

  private var currentID: Int64 = 0
  var onDelete: ((Int64) -> Void)?

  override init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(identifier: identifier)
    let delete = HoverIconButton.sidebarIcon("xmark", description: "Delete from History")
    delete.target = self
    delete.action = #selector(deleteTapped)
    hoverButton = delete
  }

  func configure(with entry: BrowsingHistory.Entry) {
    currentID = entry.id
    titleLabel.stringValue = entry.title.isEmpty ? entry.url : entry.title
    // `host()` returns nil for atypical schemes; the full URL keeps
    // the row recognisable.
    let host = URL(string: entry.url)?.host(percentEncoded: false)
    detailLabel.stringValue = host ?? entry.url
    iconView.image =
      host.flatMap { $0.isEmpty ? nil : FaviconCache.shared.image(for: $0) }
      ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    captionLabel.stringValue = Self.timeFormatter.string(from: entry.visitedAt)
    titleLabel.toolTip = entry.title.isEmpty ? nil : "\(entry.title)\n\(entry.url)"
    detailLabel.toolTip = entry.url
    needsLayout = true
  }

  @objc private func deleteTapped() { onDelete?(currentID) }
}
