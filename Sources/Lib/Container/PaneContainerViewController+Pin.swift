import AppKit

/// Column pinning: lift a column out of the horizontal scroll flow into
/// a fixed leading overlay so it stays on screen while the other columns
/// scroll *under* it (CSS `position: sticky`). Mirrors how the sidebar
/// reserves a leading `contentInsets.left` lane while overlaying on top
/// — the pinned column is that same shape applied to one of the real
/// columns, composed with the sidebar reserve so the two never clobber
/// each other.
extension PaneContainerViewController {
  /// The pinned column in `vc`'s workspace, or `nil`. At most one
  /// column per workspace is pinned.
  func pinnedColumn(in vc: WorkspaceViewController) -> ColumnModel? {
    vc.workspace.columns.first { $0.isPinned }
  }

  /// Width reserved on the leading edge for `vc`'s pinned column — its
  /// width plus a one-margin gutter — or 0 when nothing is pinned.
  /// Composed with the sidebar's `currentLeadingInset` to form the
  /// scroll view's total leading content inset, so the resting columns
  /// clear the pin while a scroll still slides them under it.
  func pinnedColumnReserve(in vc: WorkspaceViewController) -> CGFloat {
    guard let pinned = pinnedColumn(in: vc),
      let width = pinned.laidOutWidth
    else { return 0 }
    return width + WorkspaceViewController.outerMargin
  }

  /// Leading content inset for `vc`: sidebar reserve + pin reserve. The
  /// one site inset writes should resolve through so the two reserves
  /// stay composed instead of overwriting one another.
  func totalLeadingInset(in vc: WorkspaceViewController) -> CGFloat {
    currentLeadingInset + pinnedColumnReserve(in: vc)
  }

  /// The part of ``totalLeadingInset(in:)`` that hides the strip for good,
  /// which is what a scroll seats columns against. A hover peek only lies
  /// over the strip, so its share is out, as is the trailing reserve that
  /// matches it: the visible band runs to the clip view's trailing edge.
  ///
  /// Worked out from the state rather than read off the scroll view, whose
  /// insets catch up with a peek a moment after it starts or ends.
  func bandLeadingInset(in vc: WorkspaceViewController) -> CGFloat {
    totalLeadingInset(in: vc) - hoverPeekScrollCompensation
  }

  /// Leading x for a pinned column's overlay: the sidebar reserve minus
  /// any hover-peek compensation — so the pin stays put during a peek,
  /// matching the columns it overlays (which are compensated to not
  /// shift) — plus the outer gutter.
  func pinnedOverlayLeading() -> CGFloat {
    currentLeadingInset - hoverPeekScrollCompensation + WorkspaceViewController.outerMargin
  }

  /// Re-apply `vc`'s content insets and reposition its pinned column
  /// overlay to match the current sidebar + pin reserves. Call after
  /// anything that changes either reserve (pin / unpin, a workspace view
  /// being seated, sidebar reveal where the per-vc loop doesn't already
  /// handle it).
  ///
  /// Both insets, because they are one decision: the leading reserve is
  /// what the sidebar and the pin claim, and the trailing one is what a
  /// hover peek owes back for it (see ``peekTrailingInset``). Writing
  /// either alone leaves a workspace peeking against a range a sidebar's
  /// width short.
  func applyLeadingInset(in vc: WorkspaceViewController) {
    vc.scrollView.contentInsets.left = totalLeadingInset(in: vc)
    vc.scrollView.contentInsets.right = peekTrailingInset
    pinnedColumn(in: vc)?.pinLeadingConstraint?.constant = pinnedOverlayLeading()
  }

  /// Tear down a column's pin overlay constraints *without* returning it
  /// to the scrolling stack — for paths that remove the column entirely
  /// (close, cross-workspace move). Callers must re-apply the affected
  /// workspace's leading inset afterwards (`applyLeadingInset(in:)`) so
  /// the freed reserve doesn't linger as a phantom gap.
  func releasePinnedOverlay(_ column: ColumnModel) {
    guard column.isPinned else { return }
    setPinnedShadow(column, enabled: false)
    removePinResizeHandle(column)
    NSLayoutConstraint.deactivate(column.pinConstraints)
    column.pinConstraints = []
    column.pinLeadingConstraint = nil
    column.isPinned = false
  }

  /// Toggle the focused column's pinned state.
  public func togglePinColumn() {
    guard let column = columns[safe: focusedColumnIndex] else { return }
    // Capture an existing pin before `pinColumn` retires it, so its row
    // also repaints — otherwise the old pin's icon lingers until a reload.
    let previousPin = column.isPinned ? nil : pinnedColumn(in: currentWorkspaceVC)
    if column.isPinned {
      unpinColumn(column)
    } else {
      pinColumn(column)
    }
    refreshWorklaneColumnRow(column)
    if let prev = previousPin, prev !== column {
      refreshWorklaneColumnRow(prev)
    }
  }

  /// Move `column`'s view somewhere else in the hierarchy — `reattach`
  /// puts it back — without its panes paying for the trip.
  ///
  /// Everything hangs off the moment `removeFromSuperview` takes the view
  /// out of the *window*:
  ///
  /// - a terminal reads that as its surface being finished.
  ///   `viewDidMoveToWindow` frees it, and the view comes back carrying a
  ///   brand-new shell: the scrollback, and whatever was running in it,
  ///   gone. `keepSurfaceAlive` is the same flag a workspace switch sets,
  ///   and is sticky the same way — a close path turns it back off.
  /// - AppKit hands the first responder back to the window, so the pane
  ///   that had the keyboard quietly stops taking input.
  ///
  /// Neither is something a pin is allowed to cost.
  func reparentColumn(_ column: ColumnModel, reattach: () -> Void) {
    for pane in column.panes { pane.terminalView?.keepSurfaceAlive = true }
    let window = column.containerView.window
    let previous = window?.firstResponder
    let hadKeyboard = (previous as? NSView)?.isDescendant(of: column.containerView) ?? false
    column.containerView.removeFromSuperview()
    reattach()
    guard hadKeyboard else { return }
    // Back to whatever actually had it, not to the column's idea of where
    // focus belongs: a URL bar being typed into would otherwise hand the
    // keyboard to the web view behind it and drop the half-entered text.
    // A field editor is shared and does not survive the trip, so its
    // client — the text field — stands in for it.
    let target = (previous as? NSText)?.delegate as? NSResponder ?? previous
    window?.makeFirstResponder(target)
  }

  /// Repaint the worklane row(s) for `column` so its fold / pin indicators
  /// update without a structural reload.
  private func refreshWorklaneColumnRow(_ column: ColumnModel) {
    sidebarVC?.refreshWorklaneColumnIndicators(
      columnId: column.id, singlePaneId: column.panes.first?.id)
  }

  /// Lift `column` into the leading overlay. Assumes `column` is the
  /// focused column of the current workspace (the only interactive pin
  /// entry point).
  func pinColumn(_ column: ColumnModel) {
    let vc = currentWorkspaceVC
    // One pin per workspace: retire any existing pin first.
    if let existing = pinnedColumn(in: vc), existing !== column {
      unpinColumn(existing)
    }
    applyPin(column, in: vc)
    view.layoutSubtreeIfNeeded()
    updateHandleActiveStates()
  }

  /// Structural half of pinning, shared by the interactive `pinColumn`
  /// and session restore: reparent `column` into `vc`'s leading overlay,
  /// drop it from the scrolling stack, and reserve its width. Takes the
  /// workspace VC explicitly so restore can pin a column in a workspace
  /// that isn't current, and runs no layout / scroll pass so the restore
  /// path can settle everything in one shot later.
  func applyPin(_ column: ColumnModel, in vc: WorkspaceViewController) {
    column.isPinned = true
    let maximum = maximumFraction(for: column)
    if column.widthFraction.value > maximum.value { setWidthFraction(maximum, of: column) }
    // Swap the stack height pin for an overlay top/bottom/leading pin.
    // The width constraint is self-referential, so it survives the
    // reparent untouched and keeps the column at its current width.
    column.heightPin?.isActive = false
    // Pull the column out of the scrolling stack before reparenting so
    // the stack's arranged list is left explicitly consistent rather
    // than relying on `removeFromSuperview`'s implicit detach.
    vc.stackView.removeArrangedSubview(column.containerView)
    reparentColumn(column) {
      vc.view.addSubview(column.containerView, positioned: .above, relativeTo: vc.scrollView)
    }

    let margin = WorkspaceViewController.outerMargin
    let leading = column.containerView.leadingAnchor.constraint(
      equalTo: vc.view.leadingAnchor, constant: pinnedOverlayLeading())
    let top = column.containerView.topAnchor.constraint(
      equalTo: vc.view.topAnchor, constant: margin)
    let bottom = column.containerView.bottomAnchor.constraint(
      equalTo: vc.view.bottomAnchor, constant: -margin)
    NSLayoutConstraint.activate([leading, top, bottom])
    column.pinConstraints = [leading, top, bottom]
    column.pinLeadingConstraint = leading

    // Drop the column (and its surrounding handles) from the scrolling
    // stack and reserve its width on the leading edge.
    rebuildStackView(in: vc)
    applyLeadingInset(in: vc)
    setPinnedShadow(column, enabled: true)
    installPinResizeHandle(for: column, in: vc)
  }

  /// Resize handle on the pinned column's trailing edge so the column
  /// can be dragged wider / narrower in place, with the leading reserve
  /// following. Sits in the overlay (above the scroll view) and is always
  /// active.
  ///
  /// Unlike the in-stack handles it resizes the column it is attached to
  /// rather than the focused one: a pinned column's width sets the reserve
  /// the scrolling columns rest against, so it needs a grip of its own —
  /// and it is the one column the strip's handles cannot reach.
  private func installPinResizeHandle(for column: ColumnModel, in vc: WorkspaceViewController) {
    let handle = PaneResizeHandle(orientation: .horizontal)
    handle.isActive = true
    vc.view.addSubview(handle, positioned: .above, relativeTo: vc.scrollView)
    let margin = WorkspaceViewController.outerMargin
    NSLayoutConstraint.activate(
      PaneResizeHandle.makeConstraints(for: handle) + [
        handle.leadingAnchor.constraint(equalTo: column.containerView.trailingAnchor),
        handle.topAnchor.constraint(equalTo: vc.view.topAnchor, constant: margin),
        handle.bottomAnchor.constraint(equalTo: vc.view.bottomAnchor, constant: -margin),
      ])
    // Trailing edge, like any handle grabbed on its own column's right.
    // Shared with the in-stack handles so the snapping is stated once.
    var drag: ColumnDrag?
    handle.onDragBegan = { [weak self, weak column] in
      guard let self, let column else { return }
      drag = self.beginColumnDrag(column, pullingLeadingEdge: false)
    }
    handle.onDrag = { [weak self, weak column, weak vc] deltaX in
      drag?.travel += deltaX
      guard let self, let column, let vc, var current = drag else { return }
      self.resizeColumn(column, following: &current)
      drag = current
      self.applyLeadingInset(in: vc)
    }
    installColumnLayoutGestures(on: handle, from: column)
    column.pinResizeHandle = handle
  }

  /// Drop the pinned column's resize handle from the overlay.
  private func removePinResizeHandle(_ column: ColumnModel) {
    column.pinResizeHandle?.removeFromSuperview()
    column.pinResizeHandle = nil
  }

  /// Soft drop shadow biased to the trailing edge of a pinned column's
  /// overlay, cueing the depth that lets the scrolling columns read as
  /// passing *under* it. Cast from the column's composited content (its
  /// rounded pane surfaces with transparent gutters) rather than a
  /// `shadowPath`. Cleared when the column unpins or is removed.
  private func setPinnedShadow(_ column: ColumnModel, enabled: Bool) {
    let cv = column.containerView
    guard enabled else {
      // Only dim an existing shadow — never induce layer-backing just to
      // clear one that was never set. `masksToBounds` is intentionally
      // left as-is (NSStackView never clips, so it is harmless).
      cv.layer?.shadowOpacity = 0
      cv.layer?.shadowRadius = 0
      return
    }
    cv.wantsLayer = true
    guard let layer = cv.layer else { return }
    layer.masksToBounds = false
    layer.shadowColor = NSColor.black.cgColor
    layer.shadowOffset = CGSize(width: 5, height: 0)
    layer.shadowOpacity = 0.3
    layer.shadowRadius = 10
  }

  /// Lend a pinned column to the scrolling stack, and take it back with
  /// ``returnPinnedColumnToOverlay(in:)``. For the pane map, which is the
  /// only caller.
  ///
  /// The map zooms a workspace out with `NSScrollView.magnification`, and
  /// that scales the scroll view's document and nothing else. A pinned
  /// column is a sibling of the scroll view, so it would draw at full size
  /// over a row drawn at map scale — and the top and bottom pins holding
  /// it to the row *do* follow the row down, so its panes really are laid
  /// out that small and reflow whatever they are showing.
  ///
  /// In the stack it is a column like any other: same magnification, same
  /// stack height pin, and no second copy of the map's geometry to drift.
  /// `isPinned` stays true — it is what the sidebar reads and what a
  /// session save writes out, and nothing here is unpinning anything.
  func lendPinnedColumnToStack(in vc: WorkspaceViewController) {
    guard let column = pinnedColumn(in: vc) else { return }
    // The handle is constrained to the column from outside the scroll
    // view. Left in place it would have Auto Layout relate a magnified
    // frame to an unmagnified one, and the row's whole layout goes with
    // it; rebuilding it on the way back is cheaper than re-pointing it.
    removePinResizeHandle(column)
    NSLayoutConstraint.deactivate(column.pinConstraints)
    reparentColumn(column) {
      vc.stackView.insertArrangedSubview(column.containerView, at: 0)
    }
    // After the insert, so the column and the stack share an ancestor —
    // the ordering `insertColumn` documents at its own height pin.
    let heightPin = column.containerView.heightAnchor.constraint(
      equalTo: vc.stackView.heightAnchor,
      constant: -(WorkspaceViewController.outerMargin * 2))
    heightPin.isActive = true
    column.heightPin = heightPin
  }

  /// Hand a lent column back to the leading overlay. `pinConstraints` is
  /// held strongly by the column, so it goes back on the same pins it came
  /// off; the caller resets their constants through `applyLeadingInset`.
  func returnPinnedColumnToOverlay(in vc: WorkspaceViewController) {
    guard let column = pinnedColumn(in: vc), !column.pinConstraints.isEmpty else { return }
    column.heightPin?.isActive = false
    vc.stackView.removeArrangedSubview(column.containerView)
    reparentColumn(column) {
      vc.view.addSubview(column.containerView, positioned: .above, relativeTo: vc.scrollView)
      NSLayoutConstraint.activate(column.pinConstraints)
    }
    installPinResizeHandle(for: column, in: vc)
  }

  /// Return `column` from the leading overlay to the scrolling stack.
  func unpinColumn(_ column: ColumnModel) {
    let vc = currentWorkspaceVC
    column.isPinned = false
    setPinnedShadow(column, enabled: false)
    removePinResizeHandle(column)
    NSLayoutConstraint.deactivate(column.pinConstraints)
    column.pinConstraints = []
    column.pinLeadingConstraint = nil

    // Re-insert into the scrolling stack, then restore the stack height
    // pin (activated after `rebuildStackView` so the column and the
    // stack share a common ancestor — see the same ordering note in
    // `insertColumn`).
    reparentColumn(column) { rebuildStackView(in: vc) }
    let heightPin = column.containerView.heightAnchor.constraint(
      equalTo: vc.stackView.heightAnchor,
      constant: -(WorkspaceViewController.outerMargin * 2))
    heightPin.isActive = true
    column.heightPin = heightPin

    applyLeadingInset(in: vc)
    view.layoutSubtreeIfNeeded()
    updateHandleActiveStates()
    // Bring the now-scrolling column back into view next to where the
    // pin sat, mirroring unfold's scroll-to-focus.
    if let index = columns.firstIndex(where: { $0 === column }) {
      scrollToColumn(at: index)
    }
  }
}
