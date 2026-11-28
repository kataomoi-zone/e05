import AppKit

extension PaneContainerViewController {
  /// Fixed sidebar width in points. The container's workspace views
  /// use this for their leading inset when the sidebar is pinned
  /// open; the sidebar itself uses it for its own width. Kept as a
  /// class-level constant so the state machine animates the same
  /// anchor everywhere.
  public static let sidebarWidth: CGFloat = 260

  /// Duration of the sidebar reveal/hide animation, in seconds.
  /// Ease-out timing so the motion decelerates into place — the
  /// sidebar "settles" at its final position rather than snapping.
  public static let sidebarAnimationDuration: TimeInterval = 0.2

  /// True while the sidebar is transitioning between states. Workspace
  /// switching reads this to skip its own animation; otherwise the
  /// two animations run concurrently and stomp on each other's
  /// intermediate constraint values.
  public var isAnimatingSidebar: Bool {
    sidebarVC?.isAnimating ?? false
  }

  /// Whether the window is wide enough to pin the sidebar into: its
  /// minimum content width still left beside the sidebar, so a pinned
  /// sidebar never leaves the columns less room than the smallest window
  /// gives them. True before the window is attached, which leaves the
  /// decision to the first one made against a real width.
  var allowsPinnedSidebar: Bool {
    guard let window = view.window else { return true }
    return view.bounds.width >= window.contentMinSize.width + Self.sidebarWidth
  }

  /// Instantiate the sidebar child VC, the edge hit zone, and the
  /// initial state derived from `initiallyPinned`. Called from
  /// `viewDidLoad` after all workspace VCs are installed, so the
  /// sidebar sits on top of them in `subviews` z-order while the hit
  /// zone sits beneath for click pass-through.
  func installSidebar(initiallyPinned: Bool, initiallyCollapsedIds: [String] = []) {
    // Hit zone goes in first so the sidebar ends up above it in
    // z-order. When the sidebar is revealed it fully occludes the
    // 8pt hit zone; when hidden, the hit zone is the only thing at
    // the leading edge and its NSTrackingArea fires hover events.
    let hitZone = EdgeHoverHitZoneView()
    hitZone.onEnter = { [weak self] in self?.sidebarVC?.setEdgeHovered(true) }
    hitZone.onExit = { [weak self] in self?.sidebarVC?.setEdgeHovered(false) }
    view.addSubview(hitZone)
    NSLayoutConstraint.activate([
      hitZone.topAnchor.constraint(equalTo: view.topAnchor),
      hitZone.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      hitZone.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      hitZone.widthAnchor.constraint(equalToConstant: EdgeHoverHitZoneView.width),
    ])
    edgeHitZone = hitZone

    // Peek shield sits between the workspace VCs (already in the
    // subviews list) and the sidebar (added next), so it absorbs any
    // cursor / hit-test fall-through that NSGlassEffectView's
    // transparent regions would otherwise let descend into the
    // panes underneath. Hidden by default; the state-machine
    // application below toggles it for `.hoverPeek`.
    let shield = SidebarPeekShieldView()
    shield.translatesAutoresizingMaskIntoConstraints = false
    shield.isHidden = true
    view.addSubview(shield)
    NSLayoutConstraint.activate([
      shield.topAnchor.constraint(equalTo: view.topAnchor),
      shield.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      shield.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      shield.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
    ])
    peekShield = shield

    let vc = SidebarViewController()
    vc.container = self
    addChild(vc)
    let sv = vc.view
    sv.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(sv)
    // Start the sidebar parked off-screen (`-sidebarWidth`) when
    // hidden, or flush at x=0 when pinned. `applyInitialState`
    // below will rewrite this to match `initiallyPinned`; we just
    // need a valid constraint to mutate later.
    let leading = sv.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 0)
    NSLayoutConstraint.activate([
      sv.topAnchor.constraint(equalTo: view.topAnchor),
      leading,
      sv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      sv.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
    ])
    sidebarLeadingConstraint = leading
    sidebarVC = vc
    // Filter persisted ULID strings against the live workspace /
    // column ids before seeding. Entries that no longer correspond
    // to a live item (older session.json referencing a workspace or
    // column that's gone) are silently dropped so the seed set
    // matches the AppKit data source's reachable items exactly.
    var liveIds = Set<ULID>()
    for ws in workspaces {
      liveIds.insert(ws.id)
      for column in ws.columns {
        liveIds.insert(column.id)
      }
    }
    let seeded = Set(
      initiallyCollapsedIds.compactMap { raw -> ULID? in
        let id = ULID(raw)
        return liveIds.contains(id) ? id : nil
      })
    vc.seedCollapsed(seeded)
    // `attachContainer()` wires the DownloadsManager listener for
    // the places-section badge. Called after `sidebarVC` is set so
    // the sidebar reads through the same weak back-reference as
    // subsequent reloads.
    sidebarVC.attachContainer()
    sidebarVC.reloadWorklane()
    // Seed the initial state *before* the first layout pass so the
    // sidebar doesn't flicker from `.hidden` to `.pinnedOpen` (or
    // vice versa) when the window first appears.
    sidebarVC.applyInitialState(pinned: initiallyPinned)
  }

  /// Tell the sidebar worklane to rebuild from the current state. Called
  /// from `setFocus` (which every pane/column/workspace mutation path
  /// eventually funnels into). Skipped while a workspace switch animation
  /// is in flight to avoid mid-slide flicker — the animation's completion
  /// calls `restoreFocusInCurrentWorkspace` → `setFocus`, which re-fires
  /// this notify once the animation settles.
  ///
  /// Nil-guarded on `sidebarVC` because the first `setFocus` (from the
  /// initial `addColumn` in `viewDidLoad`) runs before `installSidebar()`.
  func notifySidebarWorklaneDidChange() {
    guard let sidebarVC, !isAnimatingWorkspaceSwitch else { return }
    sidebarVC.reloadWorklane()
    scheduleSessionAutosave()
  }

  // MARK: - State machine layout application

  /// Trailing reserve matching the hover peek's leading one, and 0 in
  /// every other state.
  ///
  /// The peek takes `sidebarWidth` off the leading edge for AppKit's
  /// cursor and tracking dispatch, then scrolls the same distance back so
  /// the columns underneath do not move. That only works while the scroll
  /// view still has the range to take it, and the leading reserve costs
  /// exactly that much at the far end: a workspace whose columns already
  /// fit on screen has none to give, the clip clamps the compensation,
  /// and its columns slide out from under a sidebar that is only meant to
  /// be lying on top of them. A matching trailing reserve keeps the range
  /// the size it was.
  var peekTrailingInset: CGFloat { hoverPeekScrollCompensation }

  /// Widen every row's trailing reserve to whatever the transition will
  /// need, before anything starts moving, and ``settlePeekTrailingReserve``
  /// brings it down to the target once everything has landed.
  ///
  /// The reserve has to outlast the move it pays for, in both directions.
  /// Shrinking it up front cost a row scrolled to its far end the range
  /// it was about to travel through: the clip clamped the origin down to
  /// the new, shorter limit, and the compensation then took the same
  /// distance again, so leaving a peek jumped its columns a sidebar's
  /// width to the left.
  private func growPeekTrailingReserve() {
    for vc in workspaceVCs {
      vc.scrollView.contentInsets.right = max(
        vc.scrollView.contentInsets.right, peekTrailingInset)
    }
  }

  /// Drop every row's trailing reserve to what the settled state owes.
  private func settlePeekTrailingReserve() {
    for vc in workspaceVCs {
      vc.scrollView.contentInsets.right = peekTrailingInset
    }
  }

  /// Cancel the leading reserve's push by moving every row's scroll
  /// origin the same distance, so a hover peek lies over the columns
  /// instead of shifting them.
  ///
  /// Relative, and deliberately so: writing `contentInsets.left` makes
  /// the scroll view move the origin itself, and this shift is what
  /// cancels that. Computing an absolute target from the origin as it was
  /// before instead throws the scroll view's own adjustment away, and
  /// every workspace slides by the sidebar's width.
  private func compensatePeekScroll(by delta: CGFloat) {
    guard delta != 0 else { return }
    for vc in workspaceVCs {
      var origin = vc.scrollView.contentView.bounds.origin
      origin.x += delta
      vc.scrollView.contentView.setBoundsOrigin(origin)
    }
  }

  /// Drive the sidebar/workspace layout to match `state`. `animated`
  /// wraps the constraint changes in an `NSAnimationContext` group;
  /// the cold-start `applyInitialState` passes `false` so the sidebar
  /// appears in its final position without a visible slide.
  ///
  /// `completion` fires on the main actor once the animation settles
  /// (or immediately when `animated == false`). The sidebar view
  /// controller uses it to clear its `isAnimating` flag.
  func applySidebarLayout(
    state: SidebarState,
    animated: Bool,
    completion: (@MainActor @Sendable () -> Void)?
  ) {
    // Every reveal and retract rewrites each workspace's leading inset
    // and shifts its clip origin, which is the ground the pane map's rows
    // are measured against — a peek retracting behind an open map would
    // slide every row's columns 260pt sideways under rects that say
    // otherwise. Leave the map first. Nothing here is reached during the
    // close: it restores the insets through `applyLeadingInset(in:)`.
    if isPaneMapOpen { closePaneMap() }
    // A slide still running ends where it was going first, whichever way
    // this transition moves things: both would write the same insets and
    // origin.
    finishRunningSidebarSlide()

    // The find bar floats centered at the pane bottom and the
    // sidebar slides in from the leading edge — they no longer
    // overlap visually, so revealing the sidebar leaves any open
    // find session intact. Auto-close on focus changes / workspace
    // switches still applies through `setFocus` and `switchWorkspace`.

    let sidebarConst: CGFloat = state.isRevealed ? 0 : -Self.sidebarWidth
    // Both revealed states inflate each workspace's
    // `scrollView.contentInsets.left` so the leftmost column starts
    // past the sidebar — the root spans the full window width in
    // every state, and any column scrolled under the sidebar gives
    // the glass a multi-coloured blur source so the panel reads as
    // Liquid Glass instead of an opaque slab. AppKit also treats the
    // leading inset region as off-document for cursor / tracking
    // dispatch, which is what keeps clicks, link `:hover`, finder
    // resize cursors, etc. from leaking through the glass while the
    // sidebar covers them.
    let pinnedInset: CGFloat = state.reservesLeadingScrollInset ? Self.sidebarWidth : 0

    // Hover-peek visually overlays without shifting the columns —
    // pinned shifts, hover-peek doesn't. The inset above is applied
    // for both, so for hover-peek we have to advance each clip
    // view's `bounds.origin.x` by the inset width to cancel the
    // visual shift the inset would otherwise introduce. Track the
    // currently-applied compensation on the container and dispatch
    // the *delta* on every state change so the user's scroll
    // position relative to the sidebar state stays coherent across
    // hidden ↔ peek ↔ pinned transitions.
    let newCompensation: CGFloat = (state == .hoverPeek) ? Self.sidebarWidth : 0
    let scrollDelta = newCompensation - hoverPeekScrollCompensation
    let insetDelta = pinnedInset - currentLeadingInset

    // Pinning and unpinning change what the column shares are shares of
    // (`columnBaseWidth`); a peek does not. The workspace on screen
    // takes its new widths now, the others when shown. The anchor is read
    // before the compensation below moves on, which its band is measured
    // with. A restored window that has not appeared is resolved from the
    // session instead.
    let reserveChanges =
      pinnedInset - newCompensation != currentLeadingInset - hoverPeekScrollCompensation
    let widthVC = reserveChanges && pendingInitialFocus == nil ? currentWorkspaceVC : nil
    let widthAnchor = widthVC.flatMap { scrollAnchor(of: $0) }
    hoverPeekScrollCompensation = newCompensation
    currentLeadingInset = pinnedInset

    // The peek shield only matters in `.hoverPeek`: hidden state has
    // no sidebar to leak under, and pinned shifts the workspace via
    // the inset above so the panes already sit clear of x<sidebarWidth.
    peekShield?.isHidden = (state != .hoverPeek)

    applyTrafficLights(revealed: state.isRevealed, animated: animated)

    guard animated else {
      sidebarLeadingConstraint?.constant = sidebarConst
      growPeekTrailingReserve()
      for vc in workspaceVCs {
        // Compose the sidebar reserve with this workspace's pinned-
        // column reserve so neither inset write clobbers the other.
        vc.scrollView.contentInsets.left = pinnedInset + pinnedColumnReserve(in: vc)
        pinnedColumn(in: vc)?.pinLeadingConstraint?.constant = pinnedOverlayLeading()
      }
      compensatePeekScroll(by: scrollDelta)
      settlePeekTrailingReserve()
      // After the reserve has settled: the scroll is measured against the
      // range the strip will keep.
      if let widthVC {
        resolveColumnWidths(in: widthVC)
        widthVC.view.layoutSubtreeIfNeeded()
        applyScrollAnchor(widthAnchor, in: widthVC)
      }
      view.layoutSubtreeIfNeeded()
      completion?()
      return
    }

    // Whether the visible content position changes between the
    // outgoing and incoming states. `.hoverPeek` is reached by
    // advancing both the inset (push content right) and the scroll
    // origin (compensate by an equal amount), so the *visible*
    // column strip stays put — the inset and origin shifts cancel.
    // `.hidden` ↔ `.pinnedOpen` transitions only move the inset, so
    // the columns slide. `.hoverPeek` ↔ `.pinnedOpen` only moves
    // the origin (inset stays at `sidebarWidth` in both), so the
    // columns also slide. `insetDelta` and `scrollDelta` are derived
    // from the *target* values tracked on the container, so the
    // exact `== 0` compare is safe (both are integer-valued).
    let snapContent = (insetDelta - scrollDelta == 0)

    // Drop the animation onto the next run-loop tick so that any
    // mouseEntered/Exited event that triggered this transition has
    // a chance to flush through AppKit's dispatch cycle first. An
    // `NSAnimationContext` started inside an event handler has a
    // known risk of collapsing to zero duration (same root cause as
    // `PaneContainerViewController+Focus.scrollToColumn`).
    DispatchQueue.main.async { [weak self] in
      guard let self else {
        completion?()
        return
      }
      // Before anything moves, whichever branch below does the moving.
      self.growPeekTrailingReserve()
      if let widthVC {
        self.slideSidebarResizingColumns(
          to: sidebarConst, pinnedInset: pinnedInset, scrollDelta: scrollDelta,
          in: widthVC, anchor: widthAnchor, completion: completion)
        return
      }
      if snapContent {
        // `.hoverPeek` transitions only — the inset/origin shifts
        // cancel visually, so we snap them synchronously and let the
        // sidebar leading constraint animate alone. This avoids the
        // start-delay that NSClipView's `animator().bounds.origin`
        // exhibits: the clip view routes through NSScrollView's
        // internal scroll machinery, which has its own deceleration
        // timing that NSAnimationContext.duration does not fully
        // override. The lag (~0.1–0.2s on a 0.2s sidebar slide) was
        // visible to the user as the column strip drifting briefly
        // out from under the sidebar at the head of the tween.
        for vc in self.workspaceVCs {
          vc.scrollView.contentInsets.left = pinnedInset + self.pinnedColumnReserve(in: vc)
          self.pinnedColumn(in: vc)?.pinLeadingConstraint?.constant = self.pinnedOverlayLeading()
        }
        self.compensatePeekScroll(by: scrollDelta)
      }
      NSAnimationContext.runAnimationGroup(
        { ctx in
          ctx.duration = Self.sidebarAnimationDuration
          ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
          ctx.allowsImplicitAnimation = true
          self.sidebarLeadingConstraint?.animator().constant = sidebarConst
          if !snapContent {
            for vc in self.workspaceVCs {
              // NSScrollView is `NSAnimatablePropertyContainer`;
              // assigning a fresh `NSEdgeInsets` through the animator
              // interpolates the inset, so the column strip slides
              // into its new start position in lockstep with the
              // sidebar slide. Used for `.hidden` ↔ `.pinnedOpen`.
              if insetDelta != 0 {
                var insets = vc.scrollView.contentInsets
                insets.left = pinnedInset + self.pinnedColumnReserve(in: vc)
                vc.scrollView.animator().contentInsets = insets
              }
              if scrollDelta != 0 {
                let newX = vc.scrollView.contentView.bounds.origin.x + scrollDelta
                vc.scrollView.contentView.animator().bounds.origin.x = newX
              }
              // Keep the pin overlay in lockstep with the columns
              // regardless of *which* delta moved them. A `.hoverPeek →
              // .pinnedOpen` toggle shifts the columns via `scrollDelta`
              // alone (`insetDelta == 0`); gating this on `insetDelta`
              // left the pin behind, opening a sidebar-wide gap.
              self.pinnedColumn(in: vc)?.pinLeadingConstraint?.constant =
                self.pinnedOverlayLeading()
            }
          }
          self.view.layoutSubtreeIfNeeded()
        },
        completionHandler: {
          MainActor.assumeIsolated {
            // Only now: the reserve that was widened for this transition
            // is what the origin travelled through, animated or not.
            self.settlePeekTrailingReserve()
            // Layout passes during the slide left the widths alone; catch
            // up with a window resized meanwhile.
            self.relayoutColumns(in: self.currentWorkspaceVC)
            completion?()
          }
        })
    }
  }

  /// End a sidebar slide still running at the state it was heading for.
  private func finishRunningSidebarSlide() {
    sidebarSlideTimer?.invalidate()
    sidebarSlideTimer = nil
    finishSidebarSlide?()
  }

  /// Slide the sidebar in or out while the workspace on screen resizes its
  /// columns to the new width, every frame of it, the way a live window
  /// resize does: each pane is laid out at each width on the way, so the
  /// dividers glide, the strip's far edge stays where it is, and nothing
  /// is drawn at a size it does not have.
  ///
  /// Driven by hand rather than through an animation group: a group
  /// either tweens only the drawn frames, leaving a pane's content at its
  /// final size inside a frame still on its way there, or animates each
  /// property on its own clock, where the scroll, the inset and the widths
  /// drift apart and the clip view clamps the scroll against a strip
  /// width from another frame. Here the sidebar, the widths, the insets
  /// and the scroll are all written from the one progress value, so every
  /// frame is a layout that holds together.
  ///
  /// The other workspaces are out of sight and take their end state at
  /// once; they lay out their widths when shown.
  private func slideSidebarResizingColumns(
    to sidebarConst: CGFloat, pinnedInset: CGFloat, scrollDelta: CGFloat,
    in vc: WorkspaceViewController, anchor: ScrollAnchor?,
    completion: (@MainActor @Sendable () -> Void)?
  ) {
    // One queued before the previous slide's timer started.
    finishRunningSidebarSlide()

    for other in workspaceVCs where other !== vc {
      other.scrollView.contentInsets.left = pinnedInset + pinnedColumnReserve(in: other)
      pinnedColumn(in: other)?.pinLeadingConstraint?.constant = pinnedOverlayLeading()
      if scrollDelta != 0 {
        var origin = other.scrollView.contentView.bounds.origin
        origin.x += scrollDelta
        other.scrollView.contentView.setBoundsOrigin(origin)
      }
    }

    let columns = vc.workspace.columns
    let fromWidths = columns.map { $0.widthConstraint?.constant ?? 0 }
    // A folded column keeps its strip.
    let toWidths = columns.map { column in
      column.isAnimatingWidth || column.isFolded
        ? column.widthConstraint?.constant ?? 0
        : resolvedWidth(column.widthFraction) ?? column.widthConstraint?.constant ?? 0
    }
    let scrollView = vc.scrollView
    let clip = scrollView.contentView
    let fromInsets = scrollView.contentInsets
    // The trailing reserve lands on its target: measured against the
    // widened one, the scroll would end where the reserve settling then
    // clamps it away.
    // A pinned column is out of the strip, and its new width is the
    // reserve the strip lands against.
    let laidOut = zip(columns, toWidths).map {
      ($0, $0.isFolded ? $1 : max($1, Self.minPaneWidth))
    }
    let pinned = laidOut.first { $0.0.isPinned }
    let strip = laidOut.filter { !$0.0.isPinned }
    var toInsets = fromInsets
    toInsets.left = pinnedInset + (pinned.map { $0.1 + WorkspaceViewController.outerMargin } ?? 0)
    toInsets.right = peekTrailingInset
    let pinLeading = pinned?.0.pinLeadingConstraint
    let fromPinLeading = pinLeading?.constant ?? 0
    let toPinLeading = pinnedOverlayLeading()
    let fromOrigin = clip.bounds.origin.x
    let focused = vc.workspace.columns[safe: vc.workspace.focusedColumnIndex]
    let toOrigin = Self.anchoredOrigin(
      anchor: anchor,
      columns: strip.map { ($0.0.id.string, $0.1) },
      focusedIndex: strip.firstIndex { $0.0 === focused } ?? -1,
      perimeter: WorkspaceViewController.outerMargin,
      handle: PaneResizeHandle.handleSize,
      clipWidth: clip.bounds.width,
      insetLeft: toInsets.left, insetRight: toInsets.right)
    let fromSidebar = sidebarLeadingConstraint?.constant ?? sidebarConst

    func lerp(_ a: CGFloat, _ b: CGFloat, _ p: CGFloat) -> CGFloat { a + (b - a) * p }
    let apply: @MainActor (CGFloat) -> Void = { [weak self] p in
      guard let self else { return }
      self.sidebarLeadingConstraint?.constant = lerp(fromSidebar, sidebarConst, p)
      // A column animating its width in is left to that animation.
      for (i, column) in columns.enumerated() where !column.isAnimatingWidth {
        column.widthConstraint?.constant = lerp(fromWidths[i], toWidths[i], p)
      }
      scrollView.contentInsets = NSEdgeInsets(
        top: fromInsets.top, left: lerp(fromInsets.left, toInsets.left, p),
        bottom: fromInsets.bottom, right: lerp(fromInsets.right, toInsets.right, p))
      pinLeading?.constant = lerp(fromPinLeading, toPinLeading, p)
      self.view.layoutSubtreeIfNeeded()
      clip.setBoundsOrigin(NSPoint(x: lerp(fromOrigin, toOrigin, p), y: 0))
      scrollView.reflectScrolledClipView(clip)
    }
    finishSidebarSlide = { [weak self] in
      guard let self else { return }
      self.finishSidebarSlide = nil
      apply(1)
      self.settlePeekTrailingReserve()
      // Layout passes during the slide left the widths alone; catch up
      // with a window resized meanwhile.
      self.relayoutColumns(in: self.currentWorkspaceVC)
      completion?()
    }

    let start = CACurrentMediaTime()
    let duration = Self.sidebarAnimationDuration
    let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
      let done = MainActor.assumeIsolated { () -> Bool in
        guard let self else { return true }
        let t = min(1, (CACurrentMediaTime() - start) / duration)
        guard t < 1 else {
          self.sidebarSlideTimer = nil
          self.finishSidebarSlide?()
          return true
        }
        apply(Self.easeOut(t))
        return false
      }
      if done { timer.invalidate() }
    }
    sidebarSlideTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  /// The ease-out curve `CAMediaTimingFunction(name: .easeOut)` draws, the
  /// cubic Bézier through (0, 0), (0, 0), (0.58, 1), (1, 1), at time `t`.
  nonisolated static func easeOut(_ t: CGFloat) -> CGFloat {
    // x(s) = 1.74 s²(1 − s) + s³ rises monotonically; find the s at t.
    var low: CGFloat = 0
    var high: CGFloat = 1
    for _ in 0..<30 {
      let s = (low + high) / 2
      if 1.74 * s * s * (1 - s) + s * s * s < t { low = s } else { high = s }
    }
    let s = (low + high) / 2
    return 3 * s * s - 2 * s * s * s
  }

  /// Where a strip whose columns have `columns`' widths is scrolled to for
  /// `anchor`, in the clip view's coordinates: the same placement
  /// `applyScrollAnchor` makes against a laid-out strip, worked out before
  /// the strip gets there so a slide can head for it.
  nonisolated static func anchoredOrigin(
    anchor: ScrollAnchor?, columns: [(id: String, width: CGFloat)], focusedIndex: Int,
    perimeter: CGFloat, handle: CGFloat, clipWidth: CGFloat,
    insetLeft: CGFloat, insetRight: CGFloat
  ) -> CGFloat {
    var x = perimeter
    var frames: [CGRect] = []
    for column in columns {
      frames.append(CGRect(x: x, y: 0, width: column.width, height: 1))
      x += column.width + handle
    }
    let contentWidth = x
    let maxOrigin = max(-insetLeft, contentWidth - clipWidth + insetRight)
    func clamp(_ origin: CGFloat) -> CGFloat { min(max(origin, -insetLeft), maxOrigin) }

    var origin = -insetLeft
    var mode: ColumnScrollMode? = .frameIn
    if let anchor, let index = columns.firstIndex(where: { $0.id == anchor.columnId }) {
      origin = clamp(bandMinX(for: anchor, columnFrame: frames[index]) - insetLeft)
      mode = anchor.focusSeated ? .settle : nil
    }
    if let mode, let focused = frames[safe: focusedIndex],
      let target = columnScrollTargetX(
        mode: mode, currentX: origin, columnMinX: focused.minX, columnWidth: focused.width,
        visibleWidth: clipWidth, contentWidth: contentWidth,
        insetLeft: insetLeft, insetRight: insetRight, gap: perimeter)
    {
      origin = target
    }
    return origin
  }

  /// Toggle the traffic lights in sync with the sidebar reveal.
  ///
  /// The OS buttons live in the window titlebar layer, above the
  /// contentView. We deliberately avoid `isHidden` here: flipping
  /// `isHidden` on `standardWindowButton` was observed to desync the
  /// key-window visual (buttons re-appeared in greyed "inactive"
  /// state on the first reveal and only regained colour after the
  /// next layout pass). `alphaValue` stays in the same render path
  /// across transitions, so the key/inactive look tracks the window
  /// state throughout the fade. `isEnabled` disables the hit region
  /// while the sidebar is hidden so the invisible buttons cannot be
  /// clicked through.
  private func applyTrafficLights(revealed: Bool, animated: Bool) {
    let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    guard let window = view.window else {
      // First call before the window is attached: defer to
      // `viewDidAppear` / the next `applySidebarLayout` call. The
      // AppDelegate initialises the window before
      // `installSidebar` runs, so this guard primarily exists for
      // unit testing without a full NSWindow.
      return
    }
    let targetAlpha: CGFloat = revealed ? 1.0 : 0.0
    // Enable/disable is synchronous, and asymmetric on purpose:
    // on reveal, enable before the fade (click works instantly,
    // even at alpha < 1); on hide, disable only after the fade
    // settles (keeps clicks working until the buttons are visibly
    // gone, and blocks ghost clicks on the invisible buttons
    // afterwards).
    if revealed {
      for type in buttons {
        window.standardWindowButton(type)?.isEnabled = true
      }
    }
    if !animated {
      for type in buttons {
        let button = window.standardWindowButton(type)
        button?.alphaValue = targetAlpha
        button?.isEnabled = revealed
      }
      return
    }
    NSAnimationContext.runAnimationGroup(
      { ctx in
        ctx.duration = Self.sidebarAnimationDuration
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        for type in buttons {
          window.standardWindowButton(type)?.animator().alphaValue = targetAlpha
        }
      },
      completionHandler: {
        MainActor.assumeIsolated {
          if !revealed {
            for type in buttons {
              window.standardWindowButton(type)?.isEnabled = false
            }
          }
        }
      })
  }
}
