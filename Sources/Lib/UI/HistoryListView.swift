import AppKit

/// Browsing history list on the `e05://history` page. Follows the
/// shared `BrowsingHistory` store while on screen, so visits from any
/// browser pane and deletions made elsewhere show without a manual
/// reload.
///
/// 40pt rows with title + "host · relative time" and a hover-revealed
/// action menu, on a transparent background the page paints behind.
/// A flat list is intentional: date-header grouping converges with
/// bookmarks folder headers and is planned as a single later pass, not
/// as a history-only divergence now.
@MainActor
final class HistoryListView: NSView {
  /// Fired on single click. UX policy: always open in a new browser
  /// column in the current workspace.
  var onOpen: ((String) -> Void)?

  /// Fired on Cmd+click. UX policy: always open in a newly created
  /// workspace whose only pane is the entry's browser pane (the
  /// container seeds it via `createWorkspace(initialAddress:)`).
  var onOpenInNewWorkspace: ((String) -> Void)?

  private let history: BrowsingHistory
  private var listenerToken: BrowsingHistoryListenerToken?
  private let scrollView = NSScrollView()
  private let tableView = FocusReportingTableView()
  private let emptyLabel = NSTextField(labelWithString: "No history yet")
  private var rows: [BrowsingHistory.Entry] = []
  nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?
  nonisolated(unsafe) private var faviconObserver: NSObjectProtocol?

  /// Cap on rows loaded into the list. 500 entries is comfortable for
  /// a flat scroll list; a planned search field will handle deeper
  /// lookups.
  private static let rowLimit = 500

  /// Fired when the list takes keyboard focus, a click on a row
  /// included, so the host can focus the pane.
  var onFocusChanged: (() -> Void)? {
    get { tableView.onFocus }
    set { tableView.onFocus = newValue }
  }

  var keyboardFocusTarget: NSView { tableView }

  init(history: BrowsingHistory) {
    self.history = history
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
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
    tableView.rowHeight = HistoryListCellView.height
    tableView.intercellSpacing = NSSize(width: 0, height: 1)
    tableView.selectionHighlightStyle = .regular
    tableView.allowsMultipleSelection = false
    tableView.style = .plain
    tableView.target = self
    tableView.action = #selector(handleClick)
    tableView.dataSource = self
    tableView.delegate = self
    scrollView.documentView = tableView
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scrollView)

    // Hover-revealed × buttons rely on NSTrackingArea with
    // `.inVisibleRect`, which doesn't deliver `mouseExited` when a
    // hovered cell scrolls out from under a stationary cursor. Watch
    // the clip view's bounds change (fired continuously during both
    // trackpad inertia and wheel scrolls) so we can force-hide every
    // row's delete button whenever the list scrolls.
    scrollView.contentView.postsBoundsChangedNotifications = true
    scrollObserver = NotificationCenter.default.addObserver(
      forName: NSView.boundsDidChangeNotification,
      object: scrollView.contentView,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.hideAllActionButtons() }
    }

    emptyLabel.font = .systemFont(ofSize: 12)
    emptyLabel.textColor = .secondaryLabelColor
    emptyLabel.drawsBackground = false
    emptyLabel.isHidden = true
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(emptyLabel)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
      emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  private func reload() {
    rows = history.mostRecent(limit: Self.rowLimit)
    tableView.reloadData()
    emptyLabel.isHidden = !rows.isEmpty
  }

  private func hideAllActionButtons() {
    tableView.enumerateAvailableRowViews { _, row in
      if let cell = self.tableView.view(
        atColumn: 0, row: row, makeIfNecessary: false
      ) as? SidebarListCellView {
        cell.forceHideHoverActions()
      }
    }
  }

  @objc private func handleClick() {
    let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
    let cmdHeld = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
    activateRow(at: row, newWorkspace: cmdHeld)
  }

  private func activateRow(at row: Int, newWorkspace: Bool) {
    guard rows.indices.contains(row) else { return }
    let url = rows[row].url
    if newWorkspace {
      onOpenInNewWorkspace?(url)
    } else {
      onOpen?(url)
    }
  }

}

// MARK: - NSTableViewDataSource

extension HistoryListView: NSTableViewDataSource {
  func numberOfRows(in _: NSTableView) -> Int { rows.count }
}

// MARK: - NSTableViewDelegate

extension HistoryListView: NSTableViewDelegate {
  func tableView(
    _ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int
  ) -> NSView? {
    let identifier = NSUserInterfaceItemIdentifier("HistoryListCell")
    let cell =
      tableView.makeView(withIdentifier: identifier, owner: self)
      as? HistoryListCellView ?? HistoryListCellView(identifier: identifier)
    cell.configure(with: rows[row])
    cell.onRowAction = { [weak self] id, action in
      self?.handleRowAction(id: id, action: action)
    }
    return cell
  }

  func tableView(_: NSTableView, rowViewForRow _: Int) -> NSTableRowView? {
    SidebarListRowView()
  }
}

// MARK: - Row action routing

extension HistoryListView {
  fileprivate func handleRowAction(id: Int64, action: HistoryRowAction) {
    guard let entry = rows.first(where: { $0.id == id }) else { return }
    switch action {
    case .delete:
      history.delete(id: entry.id)
    case .copyURL:
      let pb = NSPasteboard.general
      pb.clearContents()
      pb.setString(entry.url, forType: .string)
    case .openInCurrentWorkspace:
      onOpen?(entry.url)
    case .openInNewWorkspace:
      onOpenInNewWorkspace?(entry.url)
    }
  }
}

// MARK: - Cell actions

/// Per-row action surfaced via the trailing ellipsis menu. Single
/// callback + enum keeps the parent view as the single owner of
/// mutation / pasteboard side effects.
///
/// Same-site filtering ("history of this host") will land alongside
/// the history search UI, so it's intentionally absent here.
enum HistoryRowAction {
  case delete
  case copyURL
  case openInCurrentWorkspace
  case openInNewWorkspace
}

// MARK: - Cell

/// Compact two-line cell: page title on top (label color) and
/// "relative_time · host" on the bottom (secondary). Hovering
/// reveals a trailing ellipsis (…) button that opens a small action
/// menu (Copy URL / Delete). Transparent background so the page
/// surface shows through the row.
private final class HistoryListCellView: SidebarListCellView {
  static let height: CGFloat = 40

  /// Shared across all cells — `RelativeDateTimeFormatter` allocation
  /// is expensive enough to share, so a fast scroll doesn't pay
  /// per cell reuse.
  private static let formatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .abbreviated
    return f
  }()

  static let iconSize: CGFloat = 16

  private let iconView = NSImageView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let subtitleLabel = NSTextField(labelWithString: "")
  private let actionButton = HoverIconButton.sidebarIcon("ellipsis", description: "More actions")
  private var currentID: Int64 = 0

  var onRowAction: ((Int64, HistoryRowAction) -> Void)?

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    setup()
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  private func setup() {
    iconView.imageScaling = .scaleProportionallyUpOrDown
    iconView.imageFrameStyle = .none
    iconView.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
    titleLabel.textColor = .labelColor
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.drawsBackground = false
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    subtitleLabel.font = .systemFont(ofSize: 10)
    subtitleLabel.textColor = .secondaryLabelColor
    subtitleLabel.lineBreakMode = .byTruncatingTail
    subtitleLabel.drawsBackground = false
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    actionButton.target = self
    actionButton.action = #selector(actionTapped)
    // Hover-revealed: the cell's tracking area toggles visibility.
    actionButton.isHidden = true

    addSubview(iconView)
    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(actionButton)

    NSLayoutConstraint.activate([
      iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: Self.iconSize),
      iconView.heightAnchor.constraint(equalToConstant: Self.iconSize),

      titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
      titleLabel.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -6),

      subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
      subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

      actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
    ])
  }

  override func setHoverActionsHidden(_ hidden: Bool) {
    actionButton.isHidden = hidden
  }

  func configure(with entry: BrowsingHistory.Entry) {
    currentID = entry.id
    titleLabel.stringValue = entry.title.isEmpty ? entry.url : entry.title
    // `host()` returns nil for atypical schemes; fall back to the
    // full URL so the row is still recognisable.
    let parsedHost = URL(string: entry.url)?.host(percentEncoded: false)
    let host = parsedHost ?? entry.url
    if let parsedHost, !parsedHost.isEmpty,
      let image = FaviconCache.shared.image(for: parsedHost)
    {
      iconView.image = image
    } else {
      iconView.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    }
    // Relative time first, host last: long hosts (e.g. deep
    // artefact URLs) would otherwise consume the line and push the
    // timestamp past the truncation boundary, hiding the "when"
    // signal users rely on when scanning history.
    subtitleLabel.stringValue = "\(Self.relativeDescription(for: entry.visitedAt)) · \(host)"
    // Tooltips surface full text when the row
    // truncates either label. Title tooltip carries the URL as a
    // secondary line so a hover answers "which page was this?"
    // even when the title alone isn't distinctive. When the entry
    // has no title the main label already renders the URL, so a
    // tooltip with the same string adds no information — leave it
    // nil and let subtitleLabel remain the full-URL entry point.
    titleLabel.toolTip =
      entry.title.isEmpty
      ? nil
      : "\(entry.title)\n\(entry.url)"
    subtitleLabel.toolTip = entry.url
  }

  /// Relative-time wording that avoids `RelativeDateTimeFormatter`'s
  /// "0 秒後" / "in 0 seconds" quirk. The formatter picks future tense
  /// for sub-second deltas (the store's listener fires immediately
  /// after a visit, so the cell reloads while the interval is still
  /// effectively zero). Anything under five seconds reads as "just
  /// now"; five seconds and beyond hand back to the locale-aware
  /// formatter so "5 秒前"/"2 分前" etc. keep working.
  private static func relativeDescription(for date: Date) -> String {
    let elapsed = Date().timeIntervalSince(date)
    if elapsed < 5 { return "just now" }
    return formatter.localizedString(for: date, relativeTo: Date())
  }

  @objc private func actionTapped() {
    let menu = NSMenu()

    let copyItem = NSMenuItem(title: "Copy URL", action: #selector(menuCopyURL), keyEquivalent: "")
    copyItem.target = self
    menu.addItem(copyItem)

    menu.addItem(.separator())

    let openItem = NSMenuItem(
      title: "Open in Current Workspace",
      action: #selector(menuOpenInCurrent),
      keyEquivalent: ""
    )
    openItem.target = self
    menu.addItem(openItem)

    let openNewItem = NSMenuItem(
      title: "Open in New Workspace",
      action: #selector(menuOpenInNew),
      keyEquivalent: ""
    )
    openNewItem.target = self
    menu.addItem(openNewItem)

    menu.addItem(.separator())

    let deleteItem = NSMenuItem(title: "Delete", action: #selector(menuDelete), keyEquivalent: "")
    deleteItem.target = self
    menu.addItem(deleteItem)

    let origin = NSPoint(x: 0, y: actionButton.bounds.height)
    menu.popUp(positioning: nil, at: origin, in: actionButton)
  }

  @objc private func menuCopyURL() { onRowAction?(currentID, .copyURL) }
  @objc private func menuDelete() { onRowAction?(currentID, .delete) }
  @objc private func menuOpenInCurrent() { onRowAction?(currentID, .openInCurrentWorkspace) }
  @objc private func menuOpenInNew() { onRowAction?(currentID, .openInNewWorkspace) }
}
