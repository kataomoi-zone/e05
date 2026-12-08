import AppKit
import UniformTypeIdentifiers

/// Downloads list on the `e05://downloads` page. Follows the shared
/// `DownloadsManager` while on screen, so new transfers, pause /
/// resume / cancel and removals show live without a manual reload.
///
/// Each row shows the file's icon beside its name and a status line,
/// with a progress bar before the status while a transfer of known
/// size runs.
///
/// The trailing slot surfaces state-dependent actions directly
/// (no ellipsis menu): active rows expose pause/resume + copy URL
/// + cancel, completed rows expose reveal + copy URL + remove,
/// terminal-failure rows expose copy URL + remove. Keeping the
/// primary transport controls (pause, resume, cancel) as single
/// clicks matches the user's expectation that mid-transfer decisions
/// are quick; Copy URL is promoted to a first-class button so it
/// stays one click too even though it's less frequent.
@MainActor
final class DownloadsListView: NSView {
  /// Fired when cancel is requested on an in-flight download.
  var onCancel: ((Int64) -> Void)?
  /// Fired when pause is requested on an in-flight download.
  var onPause: ((Int64) -> Void)?
  /// Fired when resume is requested on a paused download.
  var onResume: ((Int64) -> Void)?
  /// Fired when a row is removed from the list. Only valid for
  /// terminal states (.completed / .failed / .cancelled) — in-flight
  /// rows route their trailing × through `onCancel` instead, matching
  /// the invariant "active downloads can't be removed without first
  /// being cancelled".
  var onRemove: ((Int64) -> Void)?
  /// Fired when reveal is requested on a completed row.
  /// The payload is the destination file path; empty paths are
  /// filtered by the host before opening a pane.
  var onShowInFinder: ((String) -> Void)?
  /// Fired when Copy URL is requested on any row. The payload is
  /// the download's id; the parent view controller looks up the
  /// live URL so a racing store mutation can't copy a stale string.
  var onCopyURL: ((Int64) -> Void)?

  static var rowHeight: CGFloat { DownloadsListCellView.height }

  private let manager: DownloadsManager
  private var listenerToken: DownloadsListenerToken?
  private let scrollView = NSScrollView()
  let tableView = FocusReportingTableView()
  private let emptyView = ListPageEmptyView()
  private var rows: [Download] = []

  /// Words the listed downloads must contain, in the file name or the
  /// URL.
  var query = "" {
    didSet { if query != oldValue { reload() } }
  }
  /// The downloads to list, or nil for all of them.
  var only: Set<Int64>? {
    didSet { if only != oldValue { reload() } }
  }
  nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?

  /// Fired when the list takes keyboard focus, a click on a row
  /// included, so the host can focus the pane.
  var onFocusChanged: (() -> Void)? {
    get { tableView.onFocus }
    set { tableView.onFocus = newValue }
  }

  init(manager: DownloadsManager) {
    self.manager = manager
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
    setupLayout()
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  /// Follows the manager only while in a window, as `HistoryListView`
  /// does its store.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      if let token = listenerToken { manager.removeListener(token) }
      listenerToken = nil
    } else if listenerToken == nil {
      reload()
      listenerToken = manager.addListener { [weak self] in self?.reload() }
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
  }

  private func setupLayout() {
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("downloads"))
    column.resizingMask = .autoresizingMask
    tableView.addTableColumn(column)
    tableView.headerView = nil
    tableView.backgroundColor = .clear
    tableView.rowHeight = Self.rowHeight
    tableView.intercellSpacing = .zero
    tableView.selectionHighlightStyle = .regular
    tableView.allowsMultipleSelection = false
    tableView.style = .plain
    tableView.target = self
    tableView.action = #selector(handleClick)
    tableView.dataSource = self
    tableView.delegate = self
    scrollView.documentView = tableView
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.drawsBackground = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scrollView)

    // As in the history list: `.inVisibleRect` tracking doesn't
    // deliver `mouseExited` under a stationary cursor when a hovered
    // row slides out from under it, so a scroll drops the highlight,
    // and with it the row's buttons.
    scrollView.contentView.postsBoundsChangedNotifications = true
    scrollObserver = NotificationCenter.default.addObserver(
      forName: NSView.boundsDidChangeNotification,
      object: scrollView.contentView,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.tableView.deselectAll(nil) }
    }

    addSubview(emptyView)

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
    let all = manager.all()
    let newRows = all.filter {
      (only?.contains($0.id) ?? true) && listPageMatches(query, in: $0.filename + "\n" + $0.url)
    }
    // Fast path: the manager fires listeners for *every* progress
    // tick, not just membership changes. If the row identity list
    // is unchanged we skip `reloadData` (which would re-run
    // `viewFor` on every visible cell, re-adding the row views and
    // making the hover-revealed buttons blink faster than they can be
    // clicked) and push updates
    // directly into the existing cells. Each cell's own
    // `configure` already skips button rebuilds when its (id,
    // state) hasn't changed, so the whole progress-tick path only
    // mutates the subtitle text and the progress overlay width —
    // no hit-test churn.
    let identitiesMatch =
      rows.count == newRows.count
      && zip(rows, newRows).allSatisfy { $0.id == $1.id }

    // Update the backing array *before* any table mutation so
    // `numberOfRows(in:)` (which reads `rows.count`) matches the
    // shape we're asking the table to render. Deferring this until
    // after `reloadData()` would make the table ask for the old
    // count and miss the newly inserted row, leaving fresh
    // downloads invisible until the next listener fire.
    rows = newRows
    let symbol = PaneAddress.ListPage.downloads.symbolName
    if !newRows.isEmpty {
      emptyView.show(nil, symbol: symbol)
    } else if all.isEmpty {
      emptyView.show("Files you download show up here", symbol: symbol)
    } else {
      emptyView.show("No downloads match “\(query)”", symbol: "magnifyingglass")
    }

    guard identitiesMatch else {
      tableView.reloadData()
      return
    }
    for (index, entry) in newRows.enumerated() {
      let cell =
        tableView.view(
          atColumn: 0, row: index, makeIfNecessary: false
        ) as? DownloadsListCellView
      cell?.configure(with: entry)
    }
  }

  @objc private func handleClick() {
    let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
    activateRow(at: row)
  }

  private func activateRow(at row: Int) {
    guard rows.indices.contains(row) else { return }
    let entry = rows[row]
    // UX policy: only completed rows have a row-click action
    // (reveal in a Finder pane). Downloading / paused / failed / cancelled
    // rows are inert — their state-dependent actions live in the
    // hover-revealed trailing buttons so the click target isn't
    // ambiguous with the per-state action set.
    guard entry.state == .completed else { return }
    onShowInFinder?(entry.destination)
  }

}

// MARK: - NSTableViewDataSource

extension DownloadsListView: NSTableViewDataSource {
  func numberOfRows(in _: NSTableView) -> Int { rows.count }
}

// MARK: - NSTableViewDelegate

extension DownloadsListView: NSTableViewDelegate {
  func tableView(
    _ tv: NSTableView, viewFor _: NSTableColumn?, row: Int
  ) -> NSView? {
    let identifier = NSUserInterfaceItemIdentifier("DownloadsListCell")
    let cell =
      tv.makeView(withIdentifier: identifier, owner: self)
      as? DownloadsListCellView
      ?? DownloadsListCellView(identifier: identifier)
    cell.onCancel = { [weak self] id in self?.onCancel?(id) }
    cell.onPause = { [weak self] id in self?.onPause?(id) }
    cell.onResume = { [weak self] id in self?.onResume?(id) }
    cell.onRemove = { [weak self] id in self?.onRemove?(id) }
    cell.onShowInFinder = { [weak self] path in self?.onShowInFinder?(path) }
    cell.onCopyURL = { [weak self] id in self?.onCopyURL?(id) }
    cell.configure(with: rows[row])
    return cell
  }

  func tableView(_: NSTableView, rowViewForRow _: Int) -> NSTableRowView? {
    ListPageRowView()
  }
}

// MARK: - Cell view

private final class DownloadsListCellView: ListPageHoverCellView {
  static let height: CGFloat = 48

  private static let byteFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f
  }()

  private static let relativeFormatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .abbreviated
    return f
  }()

  var onCancel: ((Int64) -> Void)?
  var onPause: ((Int64) -> Void)?
  var onResume: ((Int64) -> Void)?
  var onRemove: ((Int64) -> Void)?
  var onShowInFinder: ((String) -> Void)?
  var onCopyURL: ((Int64) -> Void)?

  private let iconView = NSImageView()
  private let titleLabel = ListPageStyle.label(font: ListPageStyle.titleFont, color: .labelColor)
  private let subtitleLabel = ListPageStyle.label(
    font: .systemFont(ofSize: 11.5), color: .secondaryLabelColor)
  private let progressBar = NSProgressIndicator()
  private let actionsStack = NSStackView()

  private var lastState: DownloadState?
  private var lastConfiguredID: Int64?
  private var lastFilename: String?
  private var currentID: Int64 = 0
  private var currentDestination: String = ""

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    setup()
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  private func setup() {
    iconView.imageScaling = .scaleProportionallyUpOrDown
    iconView.translatesAutoresizingMaskIntoConstraints = false

    progressBar.style = .bar
    progressBar.controlSize = .small
    progressBar.isIndeterminate = false
    progressBar.minValue = 0
    progressBar.maxValue = 1
    progressBar.translatesAutoresizingMaskIntoConstraints = false
    progressBar.widthAnchor.constraint(equalToConstant: 96).isActive = true

    let statusRow = NSStackView(views: [progressBar, subtitleLabel])
    statusRow.orientation = .horizontal
    statusRow.spacing = 8
    statusRow.translatesAutoresizingMaskIntoConstraints = false
    subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    titleLabel.lineBreakMode = .byTruncatingMiddle
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    actionsStack.orientation = .horizontal
    actionsStack.spacing = 4
    // Keep hidden buttons in layout, so revealing them on hover
    // doesn't move the title.
    actionsStack.detachesHiddenViews = false
    actionsStack.translatesAutoresizingMaskIntoConstraints = false

    for view in [iconView, titleLabel, statusRow, actionsStack] { addSubview(view) }

    NSLayoutConstraint.activate([
      iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: 32),
      iconView.heightAnchor.constraint(equalToConstant: 32),

      titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
      titleLabel.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 0),
      titleLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: actionsStack.leadingAnchor, constant: -8),

      statusRow.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      statusRow.topAnchor.constraint(equalTo: centerYAnchor, constant: 2),
      statusRow.trailingAnchor.constraint(
        lessThanOrEqualTo: actionsStack.leadingAnchor, constant: -8),

      actionsStack.centerYAnchor.constraint(equalTo: centerYAnchor),
      actionsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
    ])
  }

  override func highlightChanged() {
    for view in actionsStack.arrangedSubviews { view.isHidden = !isHighlighted }
  }

  func configure(with entry: Download) {
    currentID = entry.id
    currentDestination = entry.destination
    titleLabel.stringValue = entry.filename.isEmpty ? entry.url : entry.filename
    subtitleLabel.stringValue = Self.statusLine(for: entry)
    // Tooltips surface full text when the row
    // truncates either label. Title tooltip carries the source URL
    // as a secondary line so a hover reveals where the download
    // came from even if the filename alone isn't distinctive. When
    // there's no filename the main label already renders the URL,
    // so a tooltip with the same string adds no information — leave
    // it nil and let subtitleLabel remain the full-URL entry point.
    titleLabel.toolTip =
      entry.filename.isEmpty
      ? nil
      : "\(entry.filename)\n\(entry.url)"
    // For downloads the subtitle-level detail worth revealing is
    // the on-disk destination (if we have one) — otherwise the URL.
    subtitleLabel.toolTip = entry.destination.isEmpty ? entry.url : entry.destination

    // Progress is only meaningful when we know the total. A
    // `.downloading` row with `totalBytes == 0` reads as a
    // chunked / streaming transfer — the subtitle carries the
    // running byte count; the bar stays hidden.
    let showProgress =
      (entry.state == .downloading || entry.state == .paused)
      && entry.totalBytes > 0
    progressBar.isHidden = !showProgress
    if showProgress {
      progressBar.doubleValue = min(
        max(Double(entry.bytesWritten) / Double(entry.totalBytes), 0), 1)
    }

    // Only rebuild the trailing button stack when the identity or
    // state actually changed. Progress ticks on a `.downloading`
    // row fire `fireListeners()` every time the bytes written
    // advance, which re-enters `configure`. Rebuilding the stack
    // removes the hover-revealed buttons from the tracking area
    // mid-aim, so a user hovering over Cancel sees the button
    // disappear and reappear several times a second — effectively
    // un-clickable. Skipping the rebuild keeps the same button
    // instances under the cursor so hover state sticks.
    let stateChanged = lastState != entry.state
    let idChanged = lastConfiguredID != entry.id
    if stateChanged || idChanged {
      rebuildActionButtons(for: entry.state)
      lastState = entry.state
      lastConfiguredID = entry.id
    }
    // The filename arrives after the row, once a save location is set.
    if stateChanged || idChanged || lastFilename != entry.filename {
      iconView.image = Self.icon(for: entry)
      lastFilename = entry.filename
    }
  }

  /// The file's own icon once it is on disk (an app shows its icon),
  /// its type's icon before then.
  private static func icon(for entry: Download) -> NSImage {
    if entry.state == .completed, FileManager.default.fileExists(atPath: entry.destination) {
      return NSWorkspace.shared.icon(forFile: entry.destination)
    }
    let ext = (entry.filename as NSString).pathExtension
    return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
  }

  private func rebuildActionButtons(for state: DownloadState) {
    for view in actionsStack.arrangedSubviews { view.removeFromSuperview() }

    // Leading primary action: transport control for active rows,
    // reveal for completed rows, absent for terminal
    // failure states (nothing primary to do there — the user
    // either copies the URL to retry manually or removes the row).
    switch state {
    case .downloading:
      actionsStack.addArrangedSubview(
        makeButton(
          symbol: "pause.circle", tooltip: "Pause",
          action: #selector(handlePauseTapped)
        ))
    case .paused:
      actionsStack.addArrangedSubview(
        makeButton(
          symbol: "play.circle", tooltip: "Resume",
          action: #selector(handleResumeTapped)
        ))
    case .completed:
      actionsStack.addArrangedSubview(
        makeButton(
          symbol: "folder", tooltip: "Show in Finder Pane",
          action: #selector(handleShowInFinderTapped)
        ))
    case .failed, .cancelled:
      break
    }

    // Copy URL lives next to the primary because users reach for
    // it frequently enough to deserve a single click, but not so
    // frequently that it should eclipse the state-specific primary.
    actionsStack.addArrangedSubview(
      makeButton(
        symbol: "link", tooltip: "Copy URL",
        action: #selector(handleCopyURLTapped)
      ))

    // Trailing slot: cancel while the transfer is still live,
    // remove once it has terminated. The invariant is "you can't
    // remove an active download without cancelling it first" —
    // routing downloading/paused through `onCancel` enforces that
    // at the UI layer and keeps the manager's state machine from
    // having to guard callers.
    switch state {
    case .downloading, .paused:
      actionsStack.addArrangedSubview(
        makeButton(
          symbol: "xmark", tooltip: "Cancel",
          action: #selector(handleCancelTapped)
        ))
    case .completed, .failed, .cancelled:
      actionsStack.addArrangedSubview(
        makeButton(
          symbol: "xmark", tooltip: "Remove",
          action: #selector(handleRemoveTapped)
        ))
    }

    // Sync visibility to current hover state so cells rebuilt
    // under the cursor (e.g. a state transition reload triggered
    // from a WebKit progress tick) don't flicker the buttons off
    // until the next mouse move.
    for view in actionsStack.arrangedSubviews { view.isHidden = !isHighlighted }
  }

  private func makeButton(symbol: String, tooltip: String, action: Selector) -> HoverIconButton {
    let button = HoverIconButton.sidebarIcon(symbol, description: tooltip)
    button.target = self
    button.action = action
    return button
  }

  @objc private func handlePauseTapped() { onPause?(currentID) }
  @objc private func handleResumeTapped() { onResume?(currentID) }
  @objc private func handleCancelTapped() { onCancel?(currentID) }
  @objc private func handleRemoveTapped() { onRemove?(currentID) }
  @objc private func handleShowInFinderTapped() { onShowInFinder?(currentDestination) }
  @objc private func handleCopyURLTapped() { onCopyURL?(currentID) }

  // MARK: - Status line formatting

  private static func statusLine(for entry: Download) -> String {
    switch entry.state {
    case .downloading:
      // Fresh downloads carry an empty destination until the user
      // commits the NSSavePanel sheet. The transfer hasn't started
      // yet, so progress / byte counts are still zero — make the
      // wait state explicit instead of showing a misleading 0%.
      if entry.destination.isEmpty {
        return "Waiting for save location…"
      }
      if entry.totalBytes > 0 {
        let percent = Int((Double(entry.bytesWritten) / Double(entry.totalBytes)) * 100)
        return "\(percent)% · \(formatBytes(entry.bytesWritten)) / \(formatBytes(entry.totalBytes))"
      }
      let size = formatBytes(entry.bytesWritten)
      return size.isEmpty ? "Downloading…" : "Downloading… · \(size)"
    case .paused:
      if entry.totalBytes > 0 {
        let percent = Int((Double(entry.bytesWritten) / Double(entry.totalBytes)) * 100)
        return
          "Paused · \(percent)% · \(formatBytes(entry.bytesWritten)) / \(formatBytes(entry.totalBytes))"
      }
      return "Paused"
    case .completed:
      let host = URL(string: entry.url)?.host() ?? entry.url
      let size = formatBytes(entry.bytesWritten)
      let when = relative(entry.completedAt ?? entry.startedAt)
      // Size and time first, host last: long hosts (e.g. CDN
      // redirect URLs or deep GitHub artefact paths) would
      // otherwise consume the line and push the "how big / when"
      // signal past the truncation boundary. Host is secondary
      // context here and survives partial truncation just fine.
      return size.isEmpty ? "\(when) · \(host)" : "\(size) · \(when) · \(host)"
    case .failed:
      return "Failed · \(entry.errorMessage ?? "Unknown error")"
    case .cancelled:
      return "Cancelled · \(relative(entry.completedAt ?? entry.startedAt))"
    }
  }

  private static func formatBytes(_ value: Int64) -> String {
    value > 0 ? byteFormatter.string(fromByteCount: value) : ""
  }

  private static func relative(_ date: Date) -> String {
    let elapsed = Date().timeIntervalSince(date)
    if elapsed < 5 { return "just now" }
    return relativeFormatter.localizedString(for: date, relativeTo: Date())
  }
}
