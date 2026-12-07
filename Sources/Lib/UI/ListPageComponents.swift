import AppKit

/// Type and spacing shared by the history, bookmarks and downloads
/// pages, so the three read as one family.
@MainActor
enum ListPageStyle {
  static let rowHeight: CGFloat = 32
  static let sectionHeight: CGFloat = 34
  static let iconSize: CGFloat = 16
  static let titleFont = NSFont.systemFont(ofSize: 13)
  static let detailFont = NSFont.systemFont(ofSize: 12)
  static let captionFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
  static let sectionFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
  /// Below this row width the address column gives its room to the
  /// title: a title cut to a few characters says less than no address.
  static let detailColumnMinimumRowWidth: CGFloat = 440
  /// Share of the row the address column takes when shown.
  static let detailColumnShare: CGFloat = 0.3

  static func label(font: NSFont, color: NSColor) -> NSTextField {
    let label = NSTextField(labelWithString: "")
    label.font = font
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.drawsBackground = false
    label.translatesAutoresizingMaskIntoConstraints = false
    return label
  }
}

/// Hover row with a rounded highlight inset from the list edges, as
/// the system's inset table style draws, instead of the edge-to-edge
/// band a sidebar uses. Its cell shows its hover button while the row
/// is highlighted. The table highlights one row at a time; cells that
/// tracked the pointer each on their own would leave their buttons
/// showing when the list reloads or moves under a still pointer.
@MainActor
final class ListPageRowView: SidebarListRowView {
  override var isSelected: Bool {
    didSet { syncHighlight() }
  }

  override func didAddSubview(_ subview: NSView) {
    super.didAddSubview(subview)
    syncHighlight()
  }

  private func syncHighlight() {
    for case let cell as ListPageHoverCellView in subviews { cell.isHighlighted = isSelected }
  }

  override func drawSelection(in _: NSRect) {
    AppColors.hoverOverlay.setFill()
    NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 6, yRadius: 6).fill()
  }
}

/// Day or section header row. Group rows float over the rows that
/// scroll under them, so the header paints the page surface behind
/// its label rather than letting the rows show through.
@MainActor
final class ListPageSectionRowView: NSTableRowView {
  override func drawBackground(in dirtyRect: NSRect) {
    AppColors.paneSurface.setFill()
    dirtyRect.fill()
  }
}

/// Label of a section header row, sitting low in the row so the gap
/// above it separates the section from the one before.
@MainActor
final class ListPageSectionCellView: NSView {
  private let label = ListPageStyle.label(
    font: ListPageStyle.sectionFont, color: .secondaryLabelColor)

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
    ])
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  var title: String {
    get { label.stringValue }
    set { label.stringValue = newValue }
  }
}

/// Cell of a `ListPageRowView`, told when its row is highlighted.
@MainActor
class ListPageHoverCellView: NSView {
  /// Set by the row while it is highlighted, under the pointer.
  var isHighlighted = false {
    didSet { if isHighlighted != oldValue { highlightChanged() } }
  }

  /// Shows or hides what the cell reveals on hover.
  func highlightChanged() {}
}

/// One-line row: icon, title, an address column that lines up down the
/// list, and a trailing caption (a time, a count) that a hover-revealed
/// button takes the place of.
@MainActor
class ListPageItemCellView: ListPageHoverCellView {
  let iconView = NSImageView()
  let titleLabel = ListPageStyle.label(font: ListPageStyle.titleFont, color: .labelColor)
  let detailLabel = ListPageStyle.label(
    font: ListPageStyle.detailFont, color: .secondaryLabelColor)
  let captionLabel = ListPageStyle.label(
    font: ListPageStyle.captionFont, color: .tertiaryLabelColor)
  private var detailShare: NSLayoutConstraint!
  private var detailCollapsed: NSLayoutConstraint!

  override func highlightChanged() {
    hoverButton?.isHidden = !isHighlighted
    captionLabel.isHidden = isHighlighted && hoverButton != nil
  }

  /// Shown in the caption's place while the row is highlighted.
  var hoverButton: HoverIconButton? {
    didSet {
      oldValue?.removeFromSuperview()
      guard let hoverButton else { return }
      hoverButton.isHidden = !isHighlighted
      addSubview(hoverButton)
      NSLayoutConstraint.activate([
        hoverButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        hoverButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
      ])
    }
  }

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    iconView.imageScaling = .scaleProportionallyUpOrDown
    iconView.translatesAutoresizingMaskIntoConstraints = false
    detailLabel.lineBreakMode = .byTruncatingMiddle
    captionLabel.alignment = .right
    for label in [titleLabel, detailLabel] {
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    captionLabel.setContentHuggingPriority(.required, for: .horizontal)
    captionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    for view in [iconView, titleLabel, detailLabel, captionLabel] { addSubview(view) }

    detailShare = detailLabel.widthAnchor.constraint(
      equalTo: widthAnchor, multiplier: ListPageStyle.detailColumnShare)
    detailCollapsed = detailLabel.widthAnchor.constraint(equalToConstant: 0)
    NSLayoutConstraint.activate([
      iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: ListPageStyle.iconSize),
      iconView.heightAnchor.constraint(equalToConstant: ListPageStyle.iconSize),
      titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
      titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      titleLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: detailLabel.leadingAnchor, constant: -16),
      detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      detailLabel.trailingAnchor.constraint(equalTo: captionLabel.leadingAnchor, constant: -12),
      captionLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      captionLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      // As wide as "00:00", so "9:59" leaves the address column where
      // "23:59" does.
      captionLabel.widthAnchor.constraint(
        greaterThanOrEqualToConstant: ceil(
          ("00:00" as NSString).size(withAttributes: [.font: ListPageStyle.captionFont]).width)),
      detailShare,
    ])
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  override func layout() {
    let showDetail =
      !detailLabel.stringValue.isEmpty
      && bounds.width >= ListPageStyle.detailColumnMinimumRowWidth
    if detailShare.isActive != showDetail {
      detailShare.isActive = showDetail
      detailCollapsed.isActive = !showDetail
    }
    super.layout()
  }
}

/// Centered symbol and line shown in place of an empty list.
@MainActor
final class ListPageEmptyView: NSView {
  private let imageView = NSImageView()
  private let label = ListPageStyle.label(
    font: .systemFont(ofSize: 13), color: .secondaryLabelColor)

  init() {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    imageView.symbolConfiguration = .init(pointSize: 28, weight: .light)
    imageView.contentTintColor = .tertiaryLabelColor
    imageView.translatesAutoresizingMaskIntoConstraints = false
    label.alignment = .center
    let stack = NSStackView(views: [imageView, label])
    stack.orientation = .vertical
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: centerXAnchor),
      // Above center: the eye lands on the top third of an empty pane.
      stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -40),
      stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
    ])
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) { fatalError() }

  /// Shows `text` under `symbol`, or hides the view for a nil text.
  func show(_ text: String?, symbol: String) {
    isHidden = text == nil
    label.stringValue = text ?? ""
    imageView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
  }
}

/// Whether `text` holds every whitespace-separated word of `query`,
/// ignoring case and diacritics. Stores without a SQL search filter
/// in memory with this.
func listPageMatches(_ query: String, in text: String) -> Bool {
  query.split(whereSeparator: \.isWhitespace).allSatisfy {
    text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
  }
}
