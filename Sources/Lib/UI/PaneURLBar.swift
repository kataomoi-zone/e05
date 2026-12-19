import AppKit

/// Shared URL bar for all pane types. Displays the current address and allows navigation.
/// Toggleable visibility — when hidden, PaneHeaderView serves as fallback notification.
@MainActor
public final class PaneURLBar: NSView, NSMenuDelegate {
  public static let barHeight: CGFloat = 28

  private let backButton: HoverIconButton
  private let forwardButton: HoverIconButton
  let reloadButton: HoverIconButton
  /// Speaker affordance shown only while the page has active media
  /// playback or is currently muted. Click toggles the pane's mute
  /// flag. Sized identically to the navigation buttons so the row's
  /// vertical centering stays even.
  private let muteButton: HoverIconButton
  private let foldButton: HoverIconButton
  private let urlField: NSTextField
  /// Inline zoom indicator (percent label + -/+/Reset). Hidden while
  /// `pageZoom` is at 1.0 so the URL field claims the full trailing
  /// space; revealed and updated via `setZoomPercent(_:)` whenever the
  /// focused browser pane reports a non-default zoom.
  let zoomContainer = NSStackView()
  let zoomPercentLabel = NSTextField(labelWithString: "")
  private let zoomOutInlineButton: HoverIconButton
  private let zoomInInlineButton: HoverIconButton
  private let zoomResetInlineButton = HoverIconButton(frame: .zero)

  /// Toolbar row for enabled web extensions, rebuilt from
  /// `ExtensionController.loadedExtensions` whenever the controller
  /// posts `didChangeNotification`. Placed between the URL field's
  /// trailing edge and the zoom indicator (or the fold button when
  /// zoom is hidden) so extensions sit at the right of the address,
  /// matching Chrome / Safari conventions.
  let extensionsContainer = NSStackView()
  /// `extensionsContainer.trailing == zoomContainer.leading - 6`.
  /// Active when the zoom indicator is visible.
  var extensionsTrailingToZoom: NSLayoutConstraint?
  /// `extensionsContainer.trailing == foldButton.leading - 4`.
  /// Active in the default (zoom hidden) layout.
  var extensionsTrailingToFold: NSLayoutConstraint?
  /// Per-extension toolbar buttons keyed by source URL so click
  /// handlers can recover the model identity without parsing the
  /// button's identifier or rebuilding the lookup on every event.
  private var extensionButtons: [URL: HoverIconButton] = [:]
  /// Whether the extension action row should rebuild on
  /// `didChangeNotification`. Browser panes display extension
  /// actions; terminal / finder / settings panes never run
  /// extensions, so showing the row there only adds visual noise
  /// and steals horizontal space from the URL field. The host
  /// flips this once per pane right after init.
  public var showsExtensionsRow: Bool = true {
    didSet {
      guard oldValue != showsExtensionsRow else { return }
      reloadExtensions()
    }
  }
  /// Subscription to `ExtensionController.didChangeNotification`.
  /// `nonisolated(unsafe)` mirrors the existing `Bookmarks` /
  /// `History` sidebar observer pattern — block-based observers
  /// retain their closure inside NotificationCenter, so the token
  /// is removed in `deinit`.
  nonisolated(unsafe) private var extensionsObserver: NSObjectProtocol?

  /// Whether the reload button currently shows the stop affordance.
  /// Owned by `setReloadButtonLoading(_:)` so the click handler can
  /// dispatch to either `onReload` or `onStop` without consulting
  /// the image/title, which are view-layer details.
  private(set) var isReloadLoading: Bool = false

  /// `urlField.leading == reloadButton.trailing + 4`. Active when
  /// the mute button is hidden, so the URL field hugs the reload
  /// button without leaving a gap.
  private var urlFieldLeadingToReload: NSLayoutConstraint?
  /// `urlField.leading == muteButton.trailing + 4`. Active when the
  /// mute button is visible, so the URL field shifts right to make
  /// room.
  private var urlFieldLeadingToMute: NSLayoutConstraint?

  /// Threshold under which `setZoomPercent(_:)` treats the supplied
  /// value as the 1.0 default. Wider than typical double round-trip
  /// error (e.g. `1.1 * (1/1.1)` leaves ~4e-16) so repeated zoom
  /// in/out keeps snapping the indicator back to hidden.
  private static let zoomDefaultEpsilon: CGFloat = 0.001

  /// Called when user clicks back button.
  public var onBack: (() -> Void)?
  /// Called when user clicks forward button.
  public var onForward: (() -> Void)?
  /// Called on a long-press (or secondary action) of the back button to
  /// show the back-history dropdown, anchored at the supplied view.
  public var onBackHistory: ((NSView) -> Void)?
  /// Called on a long-press of the forward button.
  public var onForwardHistory: ((NSView) -> Void)?
  /// Called when user clicks the reload button.
  public var onReload: (() -> Void)?
  /// Called when user clicks the stop button (the reload icon flips
  /// to an `xmark` while the page is loading).
  public var onStop: (() -> Void)?
  /// Called when the user clicks the speaker affordance to toggle
  /// the pane's mute flag.
  public var onMuteToggle: (() -> Void)?
  /// Called when the user picks "Mute this Site" / "Unmute this Site"
  /// from the speaker's right-click menu. The host string is the
  /// fully-qualified host of the URL the bar last displayed; the
  /// caller decides whether to add or remove the entry.
  public var onMuteSiteToggle: ((String) -> Void)?

  /// Host of the URL most recently passed to `setDisplayURL`,
  /// captured for the speaker's right-click "Mute this Site" menu.
  /// The URL bar is single-source-of-truth for what the user sees;
  /// pulling the host from here (rather than `webView.url`) keeps
  /// the menu's site reference aligned with the displayed string.
  ///
  /// `setDisplayURL` is only called by the host pane with model-
  /// derived URL strings, never with raw field-editor input or
  /// suggestion previews, so `currentHost` cannot drift to text the
  /// user is typing. A non-URL display string (e.g. an `e05://`
  /// internal scheme without a host) collapses `currentHost` to
  /// `nil` and `menuNeedsUpdate(_:)` builds an empty menu — no
  /// stale-host risk.
  private var currentHost: String?
  /// Called when the URL bar is clicked (for pane focus management).
  public var onClicked: (() -> Void)?
  /// Called when the address is clicked, to type a new one.
  public var onEditRequested: (() -> Void)?
  /// Called when user clicks the fold button.
  public var onFold: (() -> Void)?
  /// Called when the inline zoom indicator's "-" button is clicked.
  public var onZoomOut: (() -> Void)?
  /// Called when the inline zoom indicator's "+" button is clicked.
  public var onZoomIn: (() -> Void)?
  /// Called when the inline zoom indicator's "Reset" link is clicked.
  public var onZoomReset: (() -> Void)?
  /// Called when the user picks `Open Options Page` from a pinned
  /// extension's right-click menu. Routed
  /// through a separate callback (rather than reusing `onNavigate`,
  /// which would replace the current pane's content) so the host
  /// can lift it into a fresh column the way the sidebar does.
  public var onOpenURLInNewColumn: ((URL) -> Void)?
  /// Cursor entered the URL bar's bounds. The hover scheduler in
  /// `PaneContainerViewController` uses this to keep a peek alive
  /// while the user is hovering the bar itself, not just the
  /// 12pt edge hit zone above it.
  public var onHoverEnter: (() -> Void)?
  /// Cursor left the URL bar's bounds. Pairs with `onHoverEnter`
  /// to extend hover-out scheduling across the whole bar.
  public var onHoverExit: (() -> Void)?

  private var hoverTrackingArea: NSTrackingArea?

  public override init(frame: NSRect) {
    backButton = Self.makeIconButton(
      symbol: "chevron.backward",
      fallback: "\u{25C0}",
      accessibility: "Back")
    forwardButton = Self.makeIconButton(
      symbol: "chevron.forward",
      fallback: "\u{25B6}",
      accessibility: "Forward")
    reloadButton = Self.makeIconButton(
      symbol: "arrow.clockwise",
      fallback: "\u{21BB}",
      accessibility: "Reload")
    muteButton = Self.makeIconButton(
      symbol: "speaker.wave.2.fill",
      fallback: "\u{1F50A}",
      accessibility: "Toggle mute")
    foldButton = Self.makeIconButton(
      symbol: "arrow.right.and.line.vertical.and.arrow.left",
      fallback: "\u{25C4}\u{25BA}",
      accessibility: "Fold column")
    zoomOutInlineButton = Self.makeIconButton(
      symbol: "minus",
      fallback: "-",
      accessibility: "Zoom out")
    zoomInInlineButton = Self.makeIconButton(
      symbol: "plus",
      fallback: "+",
      accessibility: "Zoom in")
    urlField = NSTextField()

    super.init(frame: frame)
    wantsLayer = true
    refreshAppearance()

    setupButtons()
    setupURLField()
    setupZoomIndicator()
    setupExtensionsContainer()
    setupLayout()
  }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshAppearance()
  }

  /// Re-resolve dynamic colors against the given appearance (or self
  /// when nil). See ``PaneContainerViewController/applyThemeChrome(under:)``
  /// for why the fan-out path passes an explicit appearance.
  public func refreshAppearance(under appearance: NSAppearance? = nil) {
    layer?.backgroundColor = AppColors.popoverSurface.cgColor(
      under: appearance ?? effectiveAppearance)
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) {
    fatalError()
  }

  deinit {
    // `viewDidMoveToWindow` installs a `didResizeNotification`
    // observer on the current window. NotificationCenter stores the
    // observer as an unowned reference, so a zombie dispatch after
    // dealloc would crash. Remove here to match `CommandPaletteView`
    // / `OverlayScrollView`, which use the same pattern.
    NotificationCenter.default.removeObserver(self)
    // The extensions observer is the block-based form, which keeps
    // its closure alive inside NotificationCenter until the token
    // is removed explicitly.
    if let token = extensionsObserver {
      NotificationCenter.default.removeObserver(token)
    }
  }

  // MARK: - Icon Button Factory

  private static let iconConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)

  private static func makeIconButton(symbol: String, fallback: String, accessibility: String)
    -> HoverIconButton
  {
    let button = HoverIconButton()
    if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)?
      .withSymbolConfiguration(iconConfig)
    {
      button.image = image
      button.imagePosition = .imageOnly
    } else {
      button.title = fallback
    }
    return button
  }

  // MARK: - Setup

  private func setupButtons() {
    for button in [backButton, forwardButton, reloadButton, muteButton, foldButton] {
      button.bezelStyle = .inline
      button.isBordered = false
      button.font = .systemFont(ofSize: 10)
      button.translatesAutoresizingMaskIntoConstraints = false
    }
    backButton.target = self
    backButton.action = #selector(backAction)
    backButton.toolTip = "Back"
    forwardButton.target = self
    forwardButton.action = #selector(forwardAction)
    forwardButton.toolTip = "Forward"
    // Long-press a nav button to drop down its history (Safari/Brave).
    // A short click still fires the button's normal back/forward
    // action: the press gesture only recognises after
    // `minimumPressDuration`, so a release before then never reaches its
    // `.began` state and the button handles the click as usual.
    let backPress = NSPressGestureRecognizer(
      target: self, action: #selector(backHistoryPress(_:)))
    backPress.minimumPressDuration = 0.3
    backPress.allowableMovement = 8
    backButton.addGestureRecognizer(backPress)
    let forwardPress = NSPressGestureRecognizer(
      target: self, action: #selector(forwardHistoryPress(_:)))
    forwardPress.minimumPressDuration = 0.3
    forwardPress.allowableMovement = 8
    forwardButton.addGestureRecognizer(forwardPress)
    // Right-click a nav button to drop down the same history menu
    // (Safari/Firefox). A secondary-button click recogniser sits
    // alongside the primary-button long-press above, so the two never
    // compete for the same gesture.
    let backRightClick = NSClickGestureRecognizer(
      target: self, action: #selector(backHistoryRightClick(_:)))
    backRightClick.buttonMask = 0x2
    backButton.addGestureRecognizer(backRightClick)
    let forwardRightClick = NSClickGestureRecognizer(
      target: self, action: #selector(forwardHistoryRightClick(_:)))
    forwardRightClick.buttonMask = 0x2
    forwardButton.addGestureRecognizer(forwardRightClick)
    reloadButton.target = self
    reloadButton.action = #selector(reloadAction)
    reloadButton.toolTip = "Reload"
    muteButton.target = self
    muteButton.action = #selector(muteAction)
    muteButton.toolTip = "Mute pane"
    muteButton.isHidden = true
    // Right-click on the speaker opens a context menu with the
    // persistent "Mute this Site" toggle. The menu's items are
    // rebuilt in `menuNeedsUpdate(_:)` against the current host so
    // the label flips between Mute / Unmute without keeping a
    // separate cache.
    let muteContextMenu = NSMenu()
    muteContextMenu.delegate = self
    muteButton.menu = muteContextMenu
    foldButton.target = self
    foldButton.action = #selector(foldAction)
    foldButton.toolTip = "Fold column"

    addSubview(backButton)
    addSubview(forwardButton)
    addSubview(reloadButton)
    addSubview(muteButton)
    addSubview(foldButton)
  }

  private func setupExtensionsContainer() {
    extensionsContainer.orientation = .horizontal
    extensionsContainer.spacing = 2
    extensionsContainer.translatesAutoresizingMaskIntoConstraints = false
    // Below the URL field's floor, so a narrow pane drops the buttons
    // that do not fit rather than growing to hold them.
    extensionsContainer.setClippingResistancePriority(
      Self.urlFieldFloorPriority - 1, for: .horizontal)
    addSubview(extensionsContainer)

    // Subscribe to controller-side state changes so install /
    // remove / forget / toggle / Web Store install all reflect in
    // the toolbar without an explicit reload from the call site.
    extensionsObserver = NotificationCenter.default.addObserver(
      forName: ExtensionController.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.reloadExtensions() }
    }
    reloadExtensions()
  }

  /// Rebuild the toolbar's extension button row from the controller's
  /// snapshot. Only pinned extensions take a slot here; every other
  /// enabled extension is reached from the sidebar's Extensions list,
  /// where clicking a row opens the same popup. Buttons are rebuilt
  /// rather than diff-applied because the row is bounded by the user's
  /// pinned-extension count and rebuilding is simpler than tracking
  /// stable identity across NSStackView arranged subviews.
  private func reloadExtensions() {
    for view in extensionsContainer.arrangedSubviews {
      view.removeFromSuperview()
    }
    extensionButtons.removeAll()
    // Non-browser panes never trigger extension actions, so the
    // row stays empty and the URL field reclaims the horizontal
    // space the row would otherwise occupy.
    guard showsExtensionsRow else { return }

    let enabledEntries = ExtensionController.shared.loadedExtensions.filter { $0.isEnabled }
    for entry in enabledEntries where entry.isPinned {
      let button = makeExtensionActionButton(for: entry)
      appendExtensionButton(button)
      extensionButtons[entry.sourceURL] = button
    }
  }

  /// Add `button` at the end of the extensions row. Those that do not fit
  /// the bar go from the end, so the leading ones stay.
  func appendExtensionButton(_ button: NSView) {
    extensionsContainer.addArrangedSubview(button)
    let rank = Float(extensionsContainer.arrangedSubviews.count)
    extensionsContainer.setVisibilityPriority(
      .init(rawValue: NSStackView.VisibilityPriority.detachOnlyIfNecessary.rawValue - rank),
      for: button)
  }

  /// Action-row button for a single pinned extension. Click triggers
  /// `performAction` (popup popover), right-click surfaces a per-row
  /// context menu so the user can unpin or open the options page
  /// without opening the sidebar.
  private func makeExtensionActionButton(for entry: LoadedExtension) -> HoverIconButton {
    let button = HoverIconButton()
    let iconSize = NSSize(width: 16, height: 16)
    // Prefer the action icon (toolbar/badge surface) and fall back
    // to the extension's manifest icon — same precedence the
    // sidebar list uses, just at a smaller size.
    let actionIcon = ExtensionController.shared.defaultAction(for: entry.sourceURL)?
      .icon(for: iconSize)
    button.image = actionIcon ?? entry.icon
    button.imagePosition = .imageOnly
    button.bezelStyle = .inline
    button.isBordered = false
    button.font = .systemFont(ofSize: 10)
    button.translatesAutoresizingMaskIntoConstraints = false
    button.toolTip = entry.displayName
    button.target = self
    button.action = #selector(extensionAction(_:))
    button.menu = makePinnedContextMenu(for: entry)
    NSLayoutConstraint.activate([
      button.widthAnchor.constraint(equalToConstant: Self.extensionButtonSize),
      button.heightAnchor.constraint(equalToConstant: Self.extensionButtonSize),
    ])
    return button
  }

  /// Per-button context menu for pinned extensions. Built fresh on
  /// each rebuild so the captured `sourceURL` always tracks the
  /// snapshot row.
  private func makePinnedContextMenu(for entry: LoadedExtension) -> NSMenu {
    let menu = NSMenu()
    let unpin = NSMenuItem(
      title: "Unpin from URL Bar",
      action: #selector(menuUnpin(_:)),
      keyEquivalent: ""
    )
    unpin.target = self
    unpin.image = NSImage(systemSymbolName: "pin.slash", accessibilityDescription: nil)
    unpin.representedObject = entry.sourceURL
    menu.addItem(unpin)
    let optionsURL = ExtensionController.shared.optionsPageURL(for: entry.sourceURL)
    let options = NSMenuItem(
      title: "Open Options Page",
      action: #selector(menuOpenOptions(_:)),
      keyEquivalent: ""
    )
    options.target = self
    options.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
    options.representedObject = entry.sourceURL
    options.isEnabled = optionsURL != nil
    menu.addItem(options)
    return menu
  }

  /// Diameter of the pinned-action buttons. Matches the existing
  /// zoom-indicator buttons so the row reads as a single rhythm of
  /// 22pt squares.
  private static let extensionButtonSize: CGFloat = 22

  /// Below everything else the bar takes part in, a pane's width and the
  /// zoom indicator's text among them: the floor only settles whether the
  /// field or an extension button gives way first, and the bar's fitting
  /// width counts neither.
  private static let urlFieldFloorPriority =
    NSLayoutConstraint.Priority.fittingSizeCompression - 1

  @objc private func extensionAction(_ sender: NSButton) {
    // Reverse-lookup keeps the URL out of the button's identifier
    // (which doesn't round-trip arbitrary URLs cleanly) at the cost
    // of an O(n) walk; n is bounded by pinned-extension count.
    guard let entry = extensionButtons.first(where: { $0.value === sender })
    else { return }
    let sourceURL = entry.key
    ExtensionController.shared.performAction(
      for: sourceURL, anchorView: sender, anchorRect: sender.bounds
    )
  }

  @objc private func menuUnpin(_ sender: NSMenuItem) {
    guard let url = sender.representedObject as? URL else { return }
    ExtensionController.shared.setPinned(false, for: url)
  }

  @objc private func menuOpenOptions(_ sender: NSMenuItem) {
    guard let url = sender.representedObject as? URL,
      let optionsURL = ExtensionController.shared.optionsPageURL(for: url)
    else { return }
    onOpenURLInNewColumn?(optionsURL)
  }

  private func setupZoomIndicator() {
    zoomPercentLabel.font = .systemFont(ofSize: 11)
    zoomPercentLabel.textColor = .secondaryLabelColor
    zoomPercentLabel.drawsBackground = false
    zoomPercentLabel.isBezeled = false
    zoomPercentLabel.isEditable = false
    zoomPercentLabel.isSelectable = false
    zoomPercentLabel.alignment = .right

    let zoomButtonSize: CGFloat = 22
    for button in [zoomOutInlineButton, zoomInInlineButton] {
      button.bezelStyle = .inline
      button.isBordered = false
      button.font = .systemFont(ofSize: 10)
      button.translatesAutoresizingMaskIntoConstraints = false
      // Pin a square hit zone so the entire button — not just the
      // SF Symbol glyph's vector path — responds to hover and
      // clicks. Without an explicit size the intrinsic content
      // size tracks the glyph, leaving the surrounding padding
      // unclaimed by the tracking area and making the `-` / `+`
      // miserable to aim at.
      NSLayoutConstraint.activate([
        button.widthAnchor.constraint(equalToConstant: zoomButtonSize),
        button.heightAnchor.constraint(equalToConstant: zoomButtonSize),
      ])
    }
    zoomOutInlineButton.target = self
    zoomOutInlineButton.action = #selector(zoomOutInlineAction)
    zoomOutInlineButton.toolTip = "Zoom out"
    zoomInInlineButton.target = self
    zoomInInlineButton.action = #selector(zoomInInlineAction)
    zoomInInlineButton.toolTip = "Zoom in"

    // Text-style reset: transparent bezel, neutral title colour to
    // match the neighbouring `121% − +` cluster (percent label uses
    // secondaryLabelColor, the icon buttons render SF Symbols with
    // the same default template tint). The earlier controlAccentColor
    // fill looked like a misplaced hyperlink on dark aqua and hit
    // the WCAG AA contrast boundary with graphite / gray accents.
    // The hover tint from `HoverIconButton` still signals
    // clickability.
    zoomResetInlineButton.bezelStyle = .inline
    zoomResetInlineButton.isBordered = false
    zoomResetInlineButton.font = .systemFont(ofSize: 11)
    zoomResetInlineButton.translatesAutoresizingMaskIntoConstraints = false
    zoomResetInlineButton.attributedTitle = NSAttributedString(
      string: "Reset",
      attributes: [
        .foregroundColor: NSColor.secondaryLabelColor,
        .font: NSFont.systemFont(ofSize: 11),
      ]
    )
    zoomResetInlineButton.target = self
    zoomResetInlineButton.action = #selector(zoomResetInlineAction)
    zoomResetInlineButton.toolTip = "Reset zoom"
    // Height matches the icon buttons so the whole cluster sits on
    // a uniform baseline; width tracks the intrinsic "Reset" title
    // plus the inline bezel's padding.
    NSLayoutConstraint.activate([
      zoomResetInlineButton.heightAnchor.constraint(equalToConstant: zoomButtonSize)
    ])

    zoomContainer.orientation = .horizontal
    zoomContainer.spacing = 4
    zoomContainer.translatesAutoresizingMaskIntoConstraints = false
    zoomContainer.addArrangedSubview(zoomPercentLabel)
    zoomContainer.addArrangedSubview(zoomOutInlineButton)
    zoomContainer.addArrangedSubview(zoomInInlineButton)
    zoomContainer.addArrangedSubview(zoomResetInlineButton)
    zoomContainer.isHidden = true

    addSubview(zoomContainer)
  }

  private func setupURLField() {
    urlField.placeholderString = "Enter URL or search..."
    urlField.font = .systemFont(ofSize: 12)
    urlField.translatesAutoresizingMaskIntoConstraints = false
    urlField.focusRingType = .none
    urlField.cell?.isScrollable = true
    // The address is typed in the floating bar; a click here opens it.
    urlField.isEditable = false
    urlField.isSelectable = false
    urlField.refusesFirstResponder = true
    // A field that cannot be edited sizes itself to its text: a long
    // address would push the extension buttons out and a short one would
    // leave the bar half empty. It takes what the buttons leave instead.
    urlField.setContentHuggingPriority(.init(1), for: .horizontal)
    urlField.setContentCompressionResistancePriority(.init(1), for: .horizontal)

    addSubview(urlField)
  }

  private func setupLayout() {
    let buttonSize: CGFloat = 22
    // URL field's trailing edge anchors to the extensions container,
    // which in turn anchors to either the zoom indicator (when
    // visible) or the fold button. The dual-constraint switch lives
    // on the extensions container, not the URL field, so the field's
    // trailing edge stays put as zoom toggles — only the extensions
    // row shifts.
    let extToZoom = extensionsContainer.trailingAnchor.constraint(
      equalTo: zoomContainer.leadingAnchor, constant: -6
    )
    let extToFold = extensionsContainer.trailingAnchor.constraint(
      equalTo: foldButton.leadingAnchor, constant: -4
    )
    extToFold.isActive = true
    extToZoom.isActive = false
    extensionsTrailingToZoom = extToZoom
    extensionsTrailingToFold = extToFold

    // The URL field anchors to the mute button when the speaker
    // affordance is visible and snaps back to the reload button when
    // it's hidden — the field reclaims the space rather than leaving
    // a gap, matching how the zoom indicator's dual-constraint switch
    // governs the extensions container.
    let urlToReload = urlField.leadingAnchor.constraint(
      equalTo: reloadButton.trailingAnchor, constant: 4
    )
    let urlToMute = urlField.leadingAnchor.constraint(
      equalTo: muteButton.trailingAnchor, constant: 4
    )
    urlToReload.isActive = true
    urlToMute.isActive = false
    urlFieldLeadingToReload = urlToReload
    urlFieldLeadingToMute = urlToMute

    // The field has no width of its own, so without a floor it would
    // shrink to nothing before an extension button gave way. A pane at
    // its own floor with the zoom shown still takes the field below it.
    let urlFieldFloor = urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120)
    urlFieldFloor.priority = Self.urlFieldFloorPriority

    NSLayoutConstraint.activate([
      backButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      backButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      backButton.widthAnchor.constraint(equalToConstant: buttonSize),
      backButton.heightAnchor.constraint(equalToConstant: buttonSize),

      forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 2),
      forwardButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      forwardButton.widthAnchor.constraint(equalToConstant: buttonSize),
      forwardButton.heightAnchor.constraint(equalToConstant: buttonSize),

      reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 2),
      reloadButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      reloadButton.widthAnchor.constraint(equalToConstant: buttonSize),
      reloadButton.heightAnchor.constraint(equalToConstant: buttonSize),

      muteButton.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 2),
      muteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      muteButton.widthAnchor.constraint(equalToConstant: buttonSize),
      muteButton.heightAnchor.constraint(equalToConstant: buttonSize),

      urlField.trailingAnchor.constraint(
        equalTo: extensionsContainer.leadingAnchor, constant: -6
      ),
      urlField.centerYAnchor.constraint(equalTo: centerYAnchor),
      urlField.heightAnchor.constraint(equalToConstant: 22),
      urlFieldFloor,

      extensionsContainer.centerYAnchor.constraint(equalTo: centerYAnchor),

      zoomContainer.trailingAnchor.constraint(equalTo: foldButton.leadingAnchor, constant: -4),
      zoomContainer.centerYAnchor.constraint(equalTo: centerYAnchor),

      foldButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      foldButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      foldButton.widthAnchor.constraint(equalToConstant: buttonSize),
      foldButton.heightAnchor.constraint(equalToConstant: buttonSize),
    ])
  }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    // The URL bar is a floating overlay over the pane's top edge.
    // When it's collapsed (alpha 0) clicks must reach the page
    // beneath instead of being absorbed by an invisible bar — the
    // overlay otherwise turns the pane's first 28pt into a dead
    // strip. Same pattern as `FindBarView.hitTest`.
    guard alphaValue > 0.01 else { return nil }
    // A click on the address is the bar's to handle (`mouseDown`): the
    // label would track it itself and swallow it.
    let hit = super.hitTest(point)
    return hit === urlField ? self : hit
  }

  // The bar floats over a page, and WebKit sets the page's own cursor
  // from its tracking area no matter what is on top of it. Only while
  // the bar shows: a cursor rect ignores alpha, so a collapsed bar
  // would otherwise hold the arrow over the page's top strip.
  public override func resetCursorRects() {
    guard alphaValue > 0.01 else { return }
    addCursorRect(bounds, cursor: .arrow)
  }

  // The floating bar holds the keyboard over this window; a click on
  // another pane's address must open the bar for that pane, not only
  // close it.
  public override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

  public override func mouseDown(with event: NSEvent) {
    if urlField.frame.contains(convert(event.locationInWindow, from: nil)) {
      onClicked?()
      onEditRequested?()
      return
    }
    // Absorb empty-area clicks instead of forwarding them up the
    // responder chain. The bar overlays a WKWebView / terminal
    // surface; without this override, clicks landing on the URL
    // bar's chrome (between the buttons and the URL field) bubble
    // through to the page beneath and trigger link activations on
    // whatever happens to be under the cursor — back / forward
    // chevrons aren't usable while a page is loaded behind them.
    onClicked?()
  }

  public override func mouseDragged(with _: NSEvent) {}
  public override func mouseUp(with _: NSEvent) {}

  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    // The tracking area uses `.inVisibleRect`, so AppKit re-computes
    // the rect against the live bounds on every event — there is
    // nothing to recreate when the view resizes. Re-adding the area
    // on every layout pass would also re-synthesise `mouseEntered`
    // / `mouseExited` if the cursor happened to be inside the
    // bounds, which fights with the host's hover scheduler. Install
    // the area lazily and leave it in place.
    if hoverTrackingArea != nil { return }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self
    )
    addTrackingArea(area)
    hoverTrackingArea = area
  }

  public override func mouseEntered(with _: NSEvent) {
    // Tracking areas fire even when the bar is alpha 0; the host
    // doesn't want a hover signal from an invisible overlay.
    guard alphaValue > 0.01 else { return }
    onHoverEnter?()
  }

  public override func mouseExited(with _: NSEvent) {
    guard alphaValue > 0.01 else { return }
    // Child tracking areas (HoverIconButton on the back / forward /
    // reload / fold buttons) fire a spurious parent mouseExited
    // when the cursor crosses into their subrect even though the
    // cursor is still inside the URL bar's outer bounds. Re-probe
    // the cursor position and swallow the exit if we're still
    // within the bar — same nested-tracking-area workaround the
    // sidebar uses.
    if cursorIsStillInsideBounds() { return }
    onHoverExit?()
  }

  /// Re-fire `onHoverEnter` if the cursor is already inside the
  /// bar's bounds. AppKit's tracking area only synthesises
  /// `mouseEntered` on bounds *entry* — when the cursor was
  /// already inside while the bar was invisible (alpha 0) and the
  /// bar then flips to visible, the host gets no signal that the
  /// cursor is on the bar. Same pattern as
  /// `EdgeHoverHitZoneView.syncHoverWithCurrentCursor`.
  ///
  /// No alpha guard here on purpose: the host calls this exactly
  /// when it knows a reveal is happening, and a previous version
  /// that gated on `alphaValue > 0.01` accidentally bailed when the
  /// caller was about to animate alpha from 0 to 1 — the model
  /// alpha hadn't been written yet, so the probe never fired and
  /// the host's hover-out timer (queued by the hit zone exit a few
  /// milliseconds earlier) ran to completion and collapsed the
  /// fresh peek. The `mouseEntered` override below still has its
  /// own alpha guard so AppKit-driven entries on an invisible bar
  /// stay silent.
  func syncHoverWithCurrentCursor() {
    guard let window else { return }
    let mouseInView = convert(window.mouseLocationOutsideOfEventStream, from: nil)
    if bounds.contains(mouseInView) {
      onHoverEnter?()
    }
  }

  // MARK: - Public API

  /// Update the displayed URL text.
  public func setDisplayURL(_ urlString: String) {
    urlField.stringValue = urlString
    if let url = URL(string: urlString),
      let host = url.host(percentEncoded: false), !host.isEmpty
    {
      currentHost = host
    } else {
      currentHost = nil
    }
  }

  /// Enable/disable back and forward buttons.
  public func setNavigationEnabled(back: Bool, forward: Bool) {
    backButton.isEnabled = back
    forwardButton.isEnabled = forward
  }

  /// Enable/disable the reload button. Kept separate from
  /// `setNavigationEnabled(back:forward:)` because availability and
  /// loading state are orthogonal axes — the focused pane may have
  /// nothing to reload (terminal pane, blank surface) even while
  /// `isReloadLoading` stays false.
  public func setReloadEnabled(_ enabled: Bool) {
    reloadButton.isEnabled = enabled
  }

  /// Swap the reload button between its idle (reload) and loading
  /// (stop) presentations. While `loading` is true the icon flips to
  /// `xmark`, the tooltip reads `Stop`, and click routes through
  /// `onStop`; on false it reverts to the reload glyph and
  /// `onReload`. Matches the affordance every mainstream browser
  /// exposes in place of a dedicated stop shortcut.
  public func setReloadButtonLoading(_ loading: Bool) {
    let symbol = loading ? "xmark" : "arrow.clockwise"
    let fallback = loading ? "\u{2715}" : "\u{21BB}"
    let accessibility = loading ? "Stop" : "Reload"
    if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)?
      .withSymbolConfiguration(Self.iconConfig)
    {
      reloadButton.image = image
      reloadButton.imagePosition = .imageOnly
      reloadButton.title = ""
    } else {
      reloadButton.image = nil
      reloadButton.title = fallback
    }
    reloadButton.toolTip = accessibility
    isReloadLoading = loading
  }

  /// Reflect the focused pane's mute / playback state in the speaker
  /// affordance. The button is hidden when the pane has nothing to
  /// say about audio (no active media, or muted on a page that
  /// isn't actually playing anything) so quiet pages don't
  /// accumulate UI noise. Visible when audio is actually emitting
  /// or when the pane is muted but a media element is still active
  /// — that second branch keeps the unmute affordance reachable
  /// after the user mutes an audible pane. When visible:
  ///   - `isMuted` shows `speaker.slash.fill` (struck-through), tip
  ///     "Unmute pane".
  ///   - playing & not muted shows `speaker.wave.2.fill`, tip
  ///     "Mute pane".
  /// Toggles the URL field's leading anchor between reload / mute so
  /// the field reclaims the slot when the speaker disappears.
  public func setMuteState(isMuted: Bool, isPlayingAudio: Bool, hasActiveMedia: Bool) {
    let visible = isPlayingAudio || (isMuted && hasActiveMedia)
    muteButton.isHidden = !visible
    if visible {
      urlFieldLeadingToReload?.isActive = false
      urlFieldLeadingToMute?.isActive = true
    } else {
      urlFieldLeadingToMute?.isActive = false
      urlFieldLeadingToReload?.isActive = true
    }
    let symbol = isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
    let accessibility = isMuted ? "Unmute pane" : "Mute pane"
    if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)?
      .withSymbolConfiguration(Self.iconConfig)
    {
      muteButton.image = image
      muteButton.imagePosition = .imageOnly
      muteButton.title = ""
    } else {
      muteButton.image = nil
      muteButton.title = isMuted ? "\u{1F507}" : "\u{1F50A}"
    }
    muteButton.toolTip = accessibility
  }

  /// Update the inline zoom indicator to reflect the focused browser
  /// pane's current `pageZoom`. Pass 1.0 to hide the indicator (the
  /// URL field reclaims the trailing space); non-default values
  /// reveal the "NNN% - + Reset" cluster with the rounded percent
  /// filled in.
  public func setZoomPercent(_ zoom: CGFloat) {
    let isAtDefault = abs(zoom - 1.0) < Self.zoomDefaultEpsilon
    zoomContainer.isHidden = isAtDefault
    if isAtDefault {
      extensionsTrailingToZoom?.isActive = false
      extensionsTrailingToFold?.isActive = true
    } else {
      extensionsTrailingToFold?.isActive = false
      extensionsTrailingToZoom?.isActive = true
      zoomPercentLabel.stringValue = "\(Int(round(zoom * 100)))%"
    }
  }

  // MARK: - Actions

  @objc private func backAction() {
    onClicked?()
    onBack?()
  }

  @objc private func forwardAction() {
    onClicked?()
    onForward?()
  }

  @objc private func backHistoryPress(_ gr: NSPressGestureRecognizer) {
    guard gr.state == .began, backButton.isEnabled else { return }
    onClicked?()
    onBackHistory?(backButton)
  }

  @objc private func forwardHistoryPress(_ gr: NSPressGestureRecognizer) {
    guard gr.state == .began, forwardButton.isEnabled else { return }
    onClicked?()
    onForwardHistory?(forwardButton)
  }

  @objc private func backHistoryRightClick(_ gr: NSClickGestureRecognizer) {
    guard backButton.isEnabled else { return }
    onClicked?()
    onBackHistory?(backButton)
  }

  @objc private func forwardHistoryRightClick(_ gr: NSClickGestureRecognizer) {
    guard forwardButton.isEnabled else { return }
    onClicked?()
    onForwardHistory?(forwardButton)
  }

  @objc private func reloadAction() {
    onClicked?()
    if isReloadLoading {
      onStop?()
    } else {
      onReload?()
    }
  }

  @objc private func muteAction() {
    onClicked?()
    onMuteToggle?()
  }

  @objc private func muteSiteAction(_ sender: NSMenuItem) {
    guard let host = sender.representedObject as? String else { return }
    onClicked?()
    onMuteSiteToggle?(host)
  }

  // MARK: - NSMenuDelegate (speaker right-click)

  /// Rebuild the speaker's right-click menu against the current
  /// host so the label flips between "Mute this Site" and "Unmute
  /// this Site" as the persistent state changes. The current host
  /// is captured per call so the menu reflects whatever URL the
  /// host last passed through `setDisplayURL`; a host-less bar
  /// (terminal / finder pane, or a non-URL display) yields an
  /// empty menu so the right-click reads as a no-op rather than
  /// dispatching against the wrong site.
  public func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === muteButton.menu else { return }
    menu.removeAllItems()
    guard let host = currentHost else { return }
    let isSiteMuted = MutedSitesStore.shared.isMuted(host: host)
    let title = isSiteMuted ? "Unmute this Site" : "Mute this Site"
    let item = NSMenuItem(
      title: title, action: #selector(muteSiteAction(_:)), keyEquivalent: "")
    item.target = self
    item.representedObject = host
    menu.addItem(item)
  }

  @objc private func foldAction() {
    onClicked?()
    onFold?()
  }

  @objc private func zoomOutInlineAction() {
    onClicked?()
    onZoomOut?()
  }

  @objc private func zoomInInlineAction() {
    onClicked?()
    onZoomIn?()
  }

  @objc private func zoomResetInlineAction() {
    onClicked?()
    onZoomReset?()
  }

}
