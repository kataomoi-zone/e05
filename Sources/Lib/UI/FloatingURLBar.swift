import AppKit

/// The one place an address or a command is typed: a field with its
/// suggestions under it, floating at the top-center of the window over
/// whatever pane it was opened for. Text starting with
/// ``URLEntryController/commandPrefix`` searches the commands.
///
/// A glass card in a child `NSPanel`, so hover and clicks over it never
/// reach the page below, laid out by frame inside a flipped view: the
/// list sets its own height (`SuggestionListView.update(items:)`), which
/// Auto Layout around self-sized content would fight. Typing is
/// `URLEntryController`'s; this view only places the list and opens and
/// closes.
@MainActor
public final class FloatingURLBar: NSView {
  private let field = NSTextField()
  private let divider = NSBox()
  private let suggestionList = SuggestionListView()
  /// Typing into `field` over `suggestionList`.
  public let entry: URLEntryController
  private let glass = NSGlassEffectView()
  private var cornerObserver: SurfaceCornerObserver?
  private let card = FloatingURLBarCard()

  private let containerWidth: CGFloat = 640
  private let inputHeight: CGFloat = 28
  private let inputSidePadding: CGFloat = 16
  private let topPadding: CGFloat = 14
  private let dividerPadding: CGFloat = 10
  private let topMargin: CGFloat = 40
  /// How far the glass extends past the visible card on every side.
  /// The Liquid Glass material draws a refractive rim hugging its own
  /// edge (no API turns it off), which reads as a hairline arc at each
  /// rounded corner over light content. Oversizing the glass pushes the
  /// rim outside the rounded clip, so only rim-free interior shows.
  private let rimClipInset: CGFloat = 4

  private var inputAreaHeight: CGFloat { topPadding + inputHeight + dividerPadding + 1 }
  private var listHeight: CGFloat {
    suggestionList.isHidden ? 0 : suggestionList.intrinsicContentSize.height
  }

  /// Called once the bar has closed, however it closed, so the host can
  /// hand the keyboard back to a pane.
  public var onDismiss: (() -> Void)?
  /// A key chord struck while the bar has the keyboard, offered before
  /// the menu bar sees it; true when the host took it.
  public var onKeyEquivalent: ((NSEvent) -> Bool)?

  private var panel: NSPanel?
  /// What the open bar watches; see `show(in:text:)`.
  nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

  public override init(frame: NSRect) {
    entry = URLEntryController(field: field, suggestionList: suggestionList)
    super.init(frame: frame)
    setup()
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  deinit {
    for token in observers { NotificationCenter.default.removeObserver(token) }
  }

  private func removeObservers() {
    for token in observers { NotificationCenter.default.removeObserver(token) }
    observers = []
  }

  private func setup() {
    // The clip sits on `self`, two levels above the glass, which is
    // oversized by `rimClipInset`. Masking the glass's direct parent is
    // bypassed by the Liquid Glass compositor, so an intermediate holder
    // carries it; `glass.cornerRadius` stays 0, its rim lying wholly in
    // the clipped-off band.
    wantsLayer = true
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    cornerObserver = SurfaceCornerObserver(applyingTo: self)

    let holder = NSView()
    holder.translatesAutoresizingMaskIntoConstraints = false
    glass.translatesAutoresizingMaskIntoConstraints = false
    card.translatesAutoresizingMaskIntoConstraints = false
    glass.contentView = card
    holder.addSubview(glass)
    addSubview(holder)
    NSLayoutConstraint.activate([
      holder.topAnchor.constraint(equalTo: topAnchor),
      holder.leadingAnchor.constraint(equalTo: leadingAnchor),
      holder.trailingAnchor.constraint(equalTo: trailingAnchor),
      holder.bottomAnchor.constraint(equalTo: bottomAnchor),
      glass.topAnchor.constraint(equalTo: holder.topAnchor, constant: -rimClipInset),
      glass.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: -rimClipInset),
      glass.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: rimClipInset),
      glass.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: rimClipInset),
    ])

    field.placeholderString = "Enter URL or search, > for commands\u{2026}"
    field.font = .systemFont(ofSize: 20, weight: .light)
    field.textColor = .labelColor
    // `isBezeled`, not `isBordered`: a fresh field is bezeled, and the
    // bezel would draw an outline over the glass.
    field.isBezeled = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.cell?.isScrollable = true
    card.addSubview(field)

    divider.boxType = .separator
    card.addSubview(divider)
    card.addSubview(suggestionList)

    entry.onListUpdated = { [weak self] in self?.layoutInPanel() }
  }

  public override func performKeyEquivalent(with event: NSEvent) -> Bool {
    onKeyEquivalent?(event) == true || super.performKeyEquivalent(with: event)
  }

  // MARK: - Layout

  private func layoutSubviews() {
    let inset = rimClipInset
    let width = card.bounds.width - inset * 2
    field.frame = NSRect(
      x: inset + inputSidePadding, y: inset + topPadding,
      width: width - inputSidePadding * 2, height: inputHeight)
    divider.frame = NSRect(
      x: inset, y: inset + topPadding + inputHeight + dividerPadding, width: width, height: 1)
    suggestionList.frame = NSRect(
      x: inset, y: inset + inputAreaHeight, width: width, height: listHeight)
  }

  /// Place the panel at the top-center of the window, as tall as the
  /// field and the rows it shows.
  private func layoutInPanel() {
    guard let panel, let parent = panel.parent else { return }
    let parentFrame = parent.frame
    let width = min(containerWidth, parentFrame.width - 40)
    let height = inputAreaHeight + listHeight
    var y = parentFrame.maxY - height - topMargin
    // The window can sit above its screen's visible area (Stage
    // Manager, split screen); keep the bar's top on screen.
    if let screen = parent.screen ?? NSScreen.main, y + height > screen.visibleFrame.maxY {
      y = screen.visibleFrame.maxY - height
    }
    panel.setFrame(
      NSRect(
        x: parentFrame.minX + (parentFrame.width - width) / 2, y: y, width: width, height: height),
      display: true)
    layoutSubviews()
  }

  // MARK: - Showing

  public var isVisible: Bool { panel?.isVisible ?? false }

  /// Open the bar over `window` holding `text`, all of it selected so
  /// the first key replaces it.
  public func show(in window: NSWindow, text: String) {
    let panel = ensurePanel(parentWindow: window)
    entry.dismissSuggestions()
    entry.setDisplayedText(text)
    if text.isEmpty {
      entry.showEmptyTextSuggestions()
    } else if entry.isCommandSearch(text) {
      entry.showCommands(for: text)
    }
    layoutInPanel()
    // An external cause can leave a panel stuck invisible while it
    // still takes keys (`logPopupAlphaRecovery`).
    if panel.alphaValue < 1 {
      logPopupAlphaRecovery(panel: panel, scope: "url-bar")
      panel.alphaValue = 1
    }
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)
    if entry.isCommandSearch(text) {
      // The prefix stays: the first key types after it.
      field.currentEditor()?.selectedRange = NSRange(
        location: (text as NSString).length, length: 0)
    } else {
      field.selectText(nil)
    }

    removeObservers()
    let center = NotificationCenter.default
    observers = [
      center.addObserver(
        forName: NSWindow.didResizeNotification, object: window, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.layoutInPanel() }
      },
      // A click outside the bar makes another window key; the field
      // editor stays first responder of the panel across that switch, so
      // no end-editing notification marks it.
      center.addObserver(
        forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.dismiss() }
      },
      // The bar is open only while it has the keyboard. Opened with the
      // app in the background, the panel cannot become key, and on
      // activation AppKit gives the keyboard to the main window instead:
      // the bar then never resigns key, and neither Esc nor a click would
      // close it. The main window turning key closes it, as a click there
      // would have.
      center.addObserver(
        forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.dismiss() }
      },
    ]
  }

  /// Close the bar and tell the host. Safe to call when it is closed.
  public func dismiss() {
    guard let panel, panel.isVisible else { return }
    removeObservers()
    entry.dismissSuggestions()
    panel.orderOut(nil)
    onDismiss?()
  }

  private func ensurePanel(parentWindow: NSWindow) -> NSPanel {
    if let existing = panel {
      if existing.parent !== parentWindow {
        existing.parent?.removeChildWindow(existing)
        parentWindow.addChildWindow(existing, ordered: .above)
      }
      return existing
    }
    let p = FloatingURLBarPanel(
      contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
    p.contentView = self
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = true
    p.level = .popUpMenu
    p.hidesOnDeactivate = true
    p.collectionBehavior = [.transient, .ignoresCycle]
    p.isReleasedWhenClosed = false
    parentWindow.addChildWindow(p, ordered: .above)
    panel = p
    return p
  }
}

/// Flipped, so the card's frame layout reads top-down.
private final class FloatingURLBarCard: NSView {
  override var isFlipped: Bool { true }
}

/// A borderless panel can't become key by default, which would keep
/// keys from the field.
private final class FloatingURLBarPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}
