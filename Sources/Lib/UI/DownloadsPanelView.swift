import AppKit

/// A small panel in the window's corner that lists the downloads under
/// way. It opens once a download has a save location, and closes
/// `lingerDuration` after the last of them settles, unless the pointer
/// is on it. The rows are the downloads page's own, actions included.
@MainActor
final class DownloadsPanelView: NSView {
  /// How long the panel stays after its downloads settle, so a finished
  /// row's Show in Finder button can still be reached.
  static let lingerDuration: TimeInterval = 6
  static let width: CGFloat = 380
  private static let maxVisibleRows = 4
  private static let inset: CGFloat = 6

  let list: DownloadsListView
  private let manager: DownloadsManager
  private var listenerToken: DownloadsListenerToken?
  private var heightConstraint: NSLayoutConstraint?
  private var hideTimer: Timer?
  private var isPointerInside = false
  private var isClosing = false
  /// The downloads on the panel, newest first. Cleared when it closes,
  /// so the next download opens it with that one alone.
  private(set) var shownIDs: [Int64] = []

  init(manager: DownloadsManager) {
    self.manager = manager
    self.list = DownloadsListView(manager: manager)
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    isHidden = true
    setup()
    // `.inVisibleRect` follows the view's bounds, so one area serves.
    // `.activeAlways`: a pointer leaving while another app is in front
    // must still let the panel close.
    addTrackingArea(
      NSTrackingArea(
        rect: .zero,
        options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
        owner: self))
  }

  /// Follows the manager only while in a window, as the lists do.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      if let token = listenerToken { manager.removeListener(token) }
      listenerToken = nil
    } else if listenerToken == nil {
      listenerToken = manager.addListener { [weak self] in self?.update() }
    }
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  private func setup() {
    wantsLayer = true
    layer?.shadowColor = NSColor.black.cgColor
    layer?.shadowOpacity = 0.25
    layer?.shadowRadius = 12
    layer?.shadowOffset = CGSize(width: 0, height: -4)

    let background = NSVisualEffectView()
    background.material = .popover
    background.blendingMode = .withinWindow
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = 10
    background.layer?.cornerCurve = .continuous
    background.layer?.masksToBounds = true
    background.layer?.borderWidth = 0.5
    background.layer?.borderColor = NSColor.separatorColor.cgColor
    background.translatesAutoresizingMaskIntoConstraints = false
    addSubview(background)
    background.addSubview(list)

    let inset = Self.inset
    let height = heightAnchor.constraint(equalToConstant: 0)
    heightConstraint = height
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Self.width),
      height,
      background.topAnchor.constraint(equalTo: topAnchor),
      background.leadingAnchor.constraint(equalTo: leadingAnchor),
      background.trailingAnchor.constraint(equalTo: trailingAnchor),
      background.bottomAnchor.constraint(equalTo: bottomAnchor),
      list.topAnchor.constraint(equalTo: background.topAnchor, constant: inset),
      list.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: inset),
      list.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -inset),
      list.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -inset),
    ])
  }

  /// Take in downloads that just got a save location, drop removed
  /// ones, and open or schedule the close to match.
  func update() {
    let all = manager.all()
    let started = all.filter {
      $0.state == .downloading && !$0.destination.isEmpty && !shownIDs.contains($0.id)
    }
    shownIDs = started.map(\.id) + shownIDs.filter { id in all.contains { $0.id == id } }
    guard !shownIDs.isEmpty else {
      close()
      return
    }
    list.only = Set(shownIDs)
    let rows = CGFloat(min(shownIDs.count, Self.maxVisibleRows))
    heightConstraint?.constant = rows * DownloadsListView.rowHeight + Self.inset * 2
    if !started.isEmpty { open() }

    let busy = all.contains { shownIDs.contains($0.id) && $0.state == .downloading }
    if busy || isPointerInside {
      hideTimer?.invalidate()
      hideTimer = nil
    } else if hideTimer == nil, !isHidden {
      let timer = Timer(timeInterval: Self.lingerDuration, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.close() }
      }
      // `.common` so the countdown keeps running during a scroll or
      // menu tracking, as the toasts' does.
      RunLoop.main.add(timer, forMode: .common)
      hideTimer = timer
    }
  }

  private func open() {
    // A download that starts during the fade-out turns it back.
    guard isHidden || isClosing else { return }
    isClosing = false
    if isHidden {
      alphaValue = 0
      isHidden = false
    }
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.2
      self.animator().alphaValue = 1
    }
  }

  private func close() {
    hideTimer?.invalidate()
    hideTimer = nil
    shownIDs = []
    guard !isHidden, !isClosing else { return }
    isClosing = true
    NSAnimationContext.runAnimationGroup(
      { ctx in
        ctx.duration = 0.2
        self.animator().alphaValue = 0
      },
      completionHandler: {
        MainActor.assumeIsolated {
          guard self.isClosing else { return }
          self.isClosing = false
          self.isHidden = true
          // A view hidden under the pointer gets no mouseExited.
          self.isPointerInside = false
        }
      }
    )
  }

  // MARK: - Pointer

  override func mouseEntered(with _: NSEvent) {
    isPointerInside = true
    update()
  }

  override func mouseExited(with _: NSEvent) {
    isPointerInside = false
    update()
  }

  // The panel floats over a page, and WebKit sets the page's own cursor
  // from its tracking area no matter what is on top of it.
  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .arrow)
  }
}
