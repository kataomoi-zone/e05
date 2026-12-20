import AppKit
import GhosttyKit
import os.log

private let logger = Logger(subsystem: LogSubsystem.app, category: "Workspaces")

extension PaneContainerViewController {
  // MARK: - Accent color palette

  /// Palette mapped positionally: `palette[i % palette.count]` is the
  /// color for the workspace displayed as "Workspace \(i + 1)". Because
  /// it tracks array position — not an id baked into the workspace
  /// itself — number and color stay aligned when workspaces are added
  /// or removed. Resolved from
  /// ``E05Preferences/accentPalette`` on every read so a Settings tab
  /// change takes effect on the next paint without a restart; unknown
  /// identifiers fall back to ``AccentPalettePreset/subway``.
  @MainActor
  public static var accentColorPalette: [NSColor] {
    AccentPalettePreset.resolve(
      PreferencesStore.shared.preferences.accentPalette
    ).colors
  }

  /// Accent color for the workspace at `position`. Wraps via modulo so any
  /// non-negative index resolves to a palette entry, keeping this function
  /// total even when the workspace count exceeds the palette length.
  /// Falls back to `.systemBlue` if the palette itself is empty (a
  /// theoretically impossible state, guarded for safety).
  @MainActor
  public static func accentColor(forWorkspaceAt position: Int) -> NSColor {
    let palette = accentColorPalette
    guard !palette.isEmpty else { return .systemBlue }
    let safePosition = max(position, 0)
    return palette[safePosition % palette.count]
  }

  // MARK: - Switching

  /// Switch to the workspace at `index` with a vertical slide animation
  /// (`.slideUp` when moving to a higher index, `.slideDown` when lower —
  /// matches the ribari mental model of a vertical workspace list).
  /// Terminal surfaces in the outgoing workspace stay alive because each
  /// workspace's columns live in their own stackView and are never
  /// detached; only the child VC's view toggles visibility.
  /// Switch to the workspace at `index`.
  ///
  /// - Parameter slidingUp:
  ///   - `nil` (default): direction is derived from index comparison
  ///     (higher index = slide up). This is what command-palette-driven
  ///     "Switch to Workspace N" uses — the visual direction matches the
  ///     spatial relationship between the current and target workspaces.
  ///   - `true` / `false`: caller pins the direction. Next/Previous cycles
  ///     (`switchWorkspaceNext` / `switchWorkspacePrevious`) use this so
  ///     a wrap (e.g. 3 → 1) still slides in the "forward" direction
  ///     rather than reversing.
  ///
  /// The two conventions intentionally differ: palette-driven switches
  /// read like spatial navigation, cycle-driven switches read like
  /// sequential navigation. Both are correct for their use case.
  /// `duration` is the slide's. A caller that brings its own transition
  /// passes 0: a slide underneath one is a second animation going the
  /// other way. `completion` is dropped if another slide takes this one
  /// over (see `animateSlide`).
  public func switchWorkspace(
    to index: Int,
    slidingUp: Bool? = nil,
    duration: TimeInterval = 0.25,
    completion: (@MainActor @Sendable () -> Void)? = nil
  ) {
    let targetCol = workspaces[safe: index]?.focusedColumnIndex ?? -1
    let targetPane =
      workspaces[safe: index]?.columns[safe: workspaces[safe: index]?.focusedColumnIndex ?? 0]?
      .focusedPaneIndex ?? -1
    logger.info(
      "switchWorkspace(to:\(index)) entry: focused=\(self.focusedWorkspaceIndex), wsCount=\(self.workspaces.count), targetCol=\(targetCol) targetPane=\(targetPane)"
    )
    guard index != focusedWorkspaceIndex,
      workspaces.indices.contains(index)
    else {
      logger.debug("switchWorkspace guard failed")
      return
    }

    // Dismiss every visible find bar in the outgoing workspace and
    // the focused pane's URL bar suggestion dropdown before the
    // slide animation begins. Per-pane persistence keeps non-focused
    // panes' find bars alive across focus changes, but the find
    // panels are child windows of the host and don't follow the
    // workspace VC's slide; without an explicit pre-slide dismiss
    // they'd hover over the incoming workspace at their old screen
    // positions. The URL bar dropdown is single-pane so the
    // focusedPane variant suffices there.
    dismissAllFindSessions(in: currentWorkspace)
    floatingURLBar.dismiss()

    let outgoing = currentWorkspace
    noteScrollAnchor(of: currentWorkspaceVC)
    preserveSurfaces(in: outgoing)

    clearAllFocusBorders(in: outgoing)
    clearAllFocusBorders(in: workspaces[index])

    let fromVC = workspaceVCs[focusedWorkspaceIndex]
    let toVC = workspaceVCs[index]
    let resolvedSlidingUp = slidingUp ?? (index > focusedWorkspaceIndex)
    focusedWorkspaceIndex = index
    showToast(workspaces[index].displayName(at: index))
    animateSlide(fromVC: fromVC, toVC: toVC, slidingUp: resolvedSlidingUp, duration: duration) {
      [weak self] in
      self?.restoreFocusInCurrentWorkspace()
      completion?()
    }
  }

  /// Apply an inline rename to the workspace identified by `id`.
  /// Whitespace-only / empty input clears `name` back to `nil` so the
  /// row reverts to its positional "Workspace N" label. Routes through
  /// `notifySidebarWorklaneDidChange` so the worklane refreshes the row
  /// with the resolved display name and the change is autosaved.
  public func renameWorkspace(id: ULID, to newName: String) {
    guard let workspace = workspaces.first(where: { $0.id == id }) else {
      logger.debug(
        "[worklane/rename] stale workspace id=\(id.string, privacy: .public)")
      return
    }
    let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    workspace.name = trimmed.isEmpty ? nil : trimmed
    notifySidebarWorklaneDidChange()
  }

  /// Animate a vertical slide from `fromVC` to `toVC` by tweening each
  /// VC's top constraint. All workspace views stay installed; only the
  /// constraint constant changes. Using constraints (instead of manual
  /// `view.frame` animation with autoresizing) lets AppKit's layout pass
  /// interpolate each intermediate frame coherently — the flaky behavior
  /// where some slides appeared instantaneous was `animator().frame` on
  /// autoresize-managed views losing its animation to geometry sync.
  ///
  /// `cleanUp` always runs once the slides end. `completion`, which
  /// lands the user in `toVC`'s workspace, is dropped if another slide
  /// takes this one over: by then the user has moved on.
  func animateSlide(
    fromVC: WorkspaceViewController,
    toVC: WorkspaceViewController,
    slidingUp: Bool,
    duration: TimeInterval = 0.25,
    // Before `cleanUp`, so a trailing closure binds here.
    completion: (@MainActor @Sendable () -> Void)? = nil,
    cleanUp: (@MainActor () -> Void)? = nil
  ) {
    // Sidebar reveal/hide and workspace slide operate on disjoint
    // constraints (`leading` vs `top`), so the two animations can
    // run concurrently without stomping. Bailing here used to leave
    // `toVC.view.isHidden = true` even after `focusedWorkspaceIndex`
    // advanced, producing a blank window until the next switch.
    guard let fromTop = fromVC.topConstraint,
      let toTop = toVC.topConstraint
    else {
      logger.error(
        "animateSlide missing constraints — from=\(fromVC.topConstraint == nil ? "nil" : "ok", privacy: .public) to=\(toVC.topConstraint == nil ? "nil" : "ok", privacy: .public)"
      )
      // Still take over a running slide, ending it here and now.
      let previous = workspaceSlide
      workspaceSlide = nil
      previous?.snap()
      isAnimatingWorkspaceSwitch = false
      resolveLayout(in: toVC)
      completion?()
      previous?.cleanUp()
      cleanUp?()
      return
    }

    let h = view.bounds.height

    // Flip the guard first — the layout pass triggered by
    // `layoutSubtreeIfNeeded` below would otherwise run `viewDidLayout`,
    // which resets every non-current VC's constant to ±h. Without this
    // guard, our just-set start position gets clobbered and the
    // animation runs from 0→0 (the "instantaneous switch" symptom).
    isAnimatingWorkspaceSwitch = true

    // A slide still running (a switch, create, close or reopen pressed
    // again before it ends) is taken over rather than left to finish
    // underneath this one: its views jump to where it would have left
    // them, and its clean-up waits to run with this one's. Its own end
    // would otherwise clear the guard above mid-slide.
    let previous = workspaceSlide
    workspaceSlideGeneration &+= 1
    let generation = workspaceSlideGeneration
    let finish: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      previous?.cleanUp()
      cleanUp?()
      // A taken-over slide's from-view can be where the slides ended.
      if fromVC !== self.currentWorkspaceVC {
        fromVC.view.isHidden = true
      }
      // Layout passes during the slide left the widths alone; catch up
      // with a window resized meanwhile. Only the last slide's workspace
      // is on screen — a taken-over one's clean-up runs inside this one's.
      if generation == self.workspaceSlideGeneration {
        self.relayoutColumns(in: toVC)
      }
    }
    workspaceSlide = WorkspaceSlide(
      generation: generation,
      snap: { [weak self] in
        guard let self else { return }
        // The height now, in case the window was resized mid-slide.
        let h = self.view.bounds.height
        NSAnimationContext.runAnimationGroup { ctx in
          // A zero-length animation replaces the running one.
          ctx.duration = 0
          fromTop.animator().constant = slidingUp ? -h : h
          toTop.animator().constant = 0
          self.view.layoutSubtreeIfNeeded()
        }
      },
      cleanUp: finish)
    // After `workspaceSlide` moves on, so the snapped slide's completion
    // handler finds itself taken over even if AppKit fires it right away.
    previous?.snap()

    // Snap target to its start position and unhide it so the animation
    // below has a visible view to interpolate. `layoutSubtreeIfNeeded`
    // commits the start-frame layout before the animator kicks in.
    toTop.constant = slidingUp ? h : -h
    // Every path onto a workspace comes through here, naming the one it
    // shows; while it was out of sight its anchor was the position.
    resolveLayout(in: toVC)
    toVC.view.isHidden = false
    // Resync every terminal surface on the incoming workspace.
    // `syncMetrics` skips forwarding to ghostty while the view's
    // ancestor chain is hidden (scrollback-preservation guard), so
    // any window resize that happened while this workspace was
    // parked stays unsent. Without this reseed,
    // `ghostty_surface_set_size` is never called after the VC flips
    // back to visible — the surface keeps rendering at its last
    // pre-hide size and the pane shows a short strip of live output
    // with the remaining rows blacked out.
    for column in toVC.workspace.columns {
      for pane in column.panes {
        pane.terminalView?.resyncSurfaceSize()
      }
    }
    view.layoutSubtreeIfNeeded()

    logger.debug(
      "animateSlide start: slidingUp=\(slidingUp ? "yes" : "no", privacy: .public) fromConst=\(fromTop.constant) toStart=\(toTop.constant) h=\(h)"
    )

    NSAnimationContext.runAnimationGroup(
      { ctx in
        ctx.duration = duration
        ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        ctx.allowsImplicitAnimation = true
        fromTop.animator().constant = slidingUp ? -h : h
        toTop.animator().constant = 0
        view.layoutSubtreeIfNeeded()
      },
      completionHandler: { [weak self] in
        MainActor.assumeIsolated {
          // A later slide took this one over and runs its clean-up.
          guard let self, self.workspaceSlide?.generation == generation else { return }
          self.workspaceSlide = nil
          self.isAnimatingWorkspaceSwitch = false
          logger.debug("animateSlide end: subviews=\(self.view.subviews.count)")
          // Order matters: move first responder to the target pane
          // BEFORE hiding the from-view. Otherwise AppKit sees the
          // current first responder land inside a hidden view, picks
          // the next-candidate (leftmost pane), and that pane's
          // `onFocusChanged` callback overwrites `ws.focusedColumnIndex`
          // to 0 before `restoreFocusInCurrentWorkspace` can run.
          completion?()
          finish()
        }
      })
  }

  public func switchWorkspace(toId id: ULID) {
    guard let idx = workspaces.firstIndex(where: { $0.id == id }) else { return }
    switchWorkspace(to: idx)
  }

  /// Advance to the next workspace with a consistent "slide up from below"
  /// direction. Wraps past the last one unless the `wrapWorkspaceSwitch`
  /// preference is disabled, in which case it stops at the last. Fixed
  /// direction matters when cycling — 3→1 should still feel like moving
  /// forward, not back.
  public func switchWorkspaceNext() {
    guard workspaces.count > 1 else { return }
    let wrap = PreferencesStore.shared.preferences.wrapWorkspaceSwitch ?? true
    let raw = focusedWorkspaceIndex + 1
    let next: Int
    if raw < workspaces.count {
      next = raw
    } else if wrap {
      next = 0
    } else {
      return
    }
    switchWorkspace(to: next, slidingUp: true)
  }

  /// Backwards counterpart. Always slides down (incoming from above).
  public func switchWorkspacePrevious() {
    guard workspaces.count > 1 else { return }
    let wrap = PreferencesStore.shared.preferences.wrapWorkspaceSwitch ?? true
    let raw = focusedWorkspaceIndex - 1
    let prev: Int
    if raw >= 0 {
      prev = raw
    } else if wrap {
      prev = workspaces.count - 1
    } else {
      return
    }
    switchWorkspace(to: prev, slidingUp: false)
  }

  // MARK: - Creation

  /// Seed address for a new workspace's first pane when the caller
  /// doesn't override it: the user's configured initial-pane kind
  /// (default a blank page). Resolved at call time so toggling the
  /// preference takes effect on the next new workspace.
  private var configuredInitialPaneAddress: PaneAddress {
    let preset = InitialPaneKindPreset.resolve(PreferencesStore.shared.preferences.initialPaneKind)
    // Finder honors the new-finder default (specific folder / inherit
    // latest); the other kinds carry their target in the address.
    return preset == .finder ? newFinderPaneAddress() : preset.address
  }

  /// Create a new workspace with an auto-assigned accent color and an
  /// initial pane, then slide it into view. The seed pane is the
  /// user's configured initial-pane kind (``InitialPaneKindPreset``,
  /// default a blank page under the floating URL bar) unless a caller passes `initialAddress` — the
  /// "Open in New Workspace" link path does, so the destination
  /// browser pane is the workspace's only pane instead of landing
  /// next to a seeded terminal. `isPrivate`
  /// propagates to the new workspace's panes: browser panes use an
  /// ephemeral `WKWebsiteDataStore`, history recording is skipped,
  /// closed-pane undo is disabled, and the focus border renders as
  /// a dotted line so the workspace reads as set apart at a glance.
  ///
  /// `after` lets callers (the worklane workspace-row context menu)
  /// pin the new workspace immediately after a specific reference id
  /// rather than appending at the trailing edge. Unknown ids fall back
  /// to the append path so a stale menu click can't strand the new
  /// workspace at an arbitrary slot — the fallback is logged when
  /// `after` was non-nil so race-debugging traces can distinguish a
  /// stale menu click from a caller that always passes `nil`. The
  /// slide direction tracks the new workspace's position relative to
  /// the currently focused one: an after-insert that lands above
  /// current focus slides down (reads as "appearing from above") and
  /// one that lands below slides up (which is also the `after == nil`
  /// append case, since the new tail is always below current focus).
  public func createWorkspace(
    isPrivate: Bool = false, after: ULID? = nil, initialAddress: PaneAddress? = nil
  ) {
    logger.info(
      "createWorkspace entry: focused=\(self.focusedWorkspaceIndex), wsCount=\(self.workspaces.count), private=\(isPrivate ? "yes" : "no", privacy: .public)"
    )

    dismissAllFindSessions(in: currentWorkspace)
    floatingURLBar.dismiss()

    let outgoing = currentWorkspace
    noteScrollAnchor(of: currentWorkspaceVC)
    preserveSurfaces(in: outgoing)
    clearAllFocusBorders(in: outgoing)

    let newWorkspace = WorkspaceModel(isPrivate: isPrivate)
    let newVC = WorkspaceViewController(workspace: newWorkspace)
    addChild(newVC)
    installWorkspaceView(newVC, makeCurrent: false)

    let fromVC = currentWorkspaceVC
    // Snapshot the focus index *before* the array insert below so
    // the slide-direction comparison below stays anchored to the
    // workspace the user was on. The pair `installWorkspaceView`
    // above and any future caller of this method must not mutate
    // `focusedWorkspaceIndex` between these two lines — if they do,
    // the comparison silently flips.
    let previousFocusedIndex = focusedWorkspaceIndex
    let insertIndex: Int
    if let after {
      if let refIdx = workspaces.firstIndex(where: { $0.id == after }) {
        insertIndex = refIdx + 1
      } else {
        logger.debug(
          "[workspaces/create] after id=\(after.string, privacy: .public) not found; falling back to append"
        )
        insertIndex = workspaces.count
      }
    } else {
      insertIndex = workspaces.count
    }
    workspaces.insert(newWorkspace, at: insertIndex)
    workspaceVCs.insert(newVC, at: insertIndex)

    // Debug-only sanity check: if `installWorkspaceView` or the array
    // inserts above gain a side effect that mutates
    // `focusedWorkspaceIndex` in a future revision, the snapshot
    // captured for the slide-direction comparison would silently
    // disagree with reality and the new workspace would slide from
    // the wrong axis. Panic in debug so the regression surfaces
    // before it's released; release builds compile this away.
    assert(
      focusedWorkspaceIndex == previousFocusedIndex,
      "createWorkspace: focusedWorkspaceIndex mutated between snapshot and slide-direction comparison"
    )

    // Advance focus so `addColumn` / `rebuildStackView` target the new
    // workspace's stackView via the computed accessors.
    focusedWorkspaceIndex = insertIndex
    let seedAddress = initialAddress ?? configuredInitialPaneAddress
    // A seeded terminal honors the new-terminal cwd preference; other
    // kinds carry it in the address (browser home URL / finder root).
    let seedDeps =
      seedAddress.kind == .terminal ? newTerminalPaneDependencies : PaneDependencies()
    addColumn(address: seedAddress, dependencies: seedDeps)
    showToast(isPrivate ? "New Private Workspace" : "New Workspace")

    // Direction: matches `switchWorkspace`'s spatial convention so
    // the slide reads "the new workspace lives at index N relative
    // to the previously focused one" rather than always sliding up.
    let slidingUp = insertIndex > previousFocusedIndex
    let opensAddressBar =
      initialAddress == nil
      && InitialPaneKindPreset.resolve(PreferencesStore.shared.preferences.initialPaneKind)
        == .addressBar
    animateSlide(fromVC: fromVC, toVC: newVC, slidingUp: slidingUp) { [weak self] in
      guard let self else { return }
      self.restoreFocusInCurrentWorkspace()
      // Opened once the slide lands: the bar sits over the window, and
      // must not show above the workspace being left.
      if opensAddressBar, self.currentWorkspace === newWorkspace,
        let pane = self.focusedPane, pane.isBlankBrowser
      {
        self.openFloatingURLBar(for: pane)
      }
    }
  }

  // MARK: - Closing

  /// Close the current workspace. Flushes the recently-closed stack (its
  /// stashed surfaces belong to the workspace we're discarding) and
  /// terminates the app when the last workspace is gone.
  /// Whether closing `workspace` should warn first: true if any of its
  /// terminal panes still has a running process (per libghostty's
  /// per-surface policy).
  func workspaceNeedsCloseConfirm(_ workspace: WorkspaceModel) -> Bool {
    workspace.columns.contains { column in
      column.panes.contains { pane in
        guard let surface = pane.terminalView?.surface else { return false }
        return ghostty_surface_needs_confirm_quit(surface)
      }
    }
  }

  public func closeCurrentWorkspace() {
    // The only workspace: closing it quits the app, so route through
    // `NSApp.terminate` and let the running-process quit confirmation own
    // the prompt. A Cancel there leaves the workspace (and its panes)
    // untouched because nothing is torn down before termination commits.
    if workspaces.count == 1 {
      NSApp.terminate(nil)
      return
    }
    if workspaceNeedsCloseConfirm(currentWorkspace) {
      presentCloseConfirmation(
        messageText: "Close this workspace?",
        informativeText: "One or more panes in this workspace have running processes."
      ) { [weak self] in self?.performCloseCurrentWorkspace() }
      return
    }
    performCloseCurrentWorkspace()
  }

  private func performCloseCurrentWorkspace() {
    logger.info(
      "closeCurrentWorkspace entry: focused=\(self.focusedWorkspaceIndex), wsCount=\(self.workspaces.count)"
    )
    dismissAllFindSessions(in: currentWorkspace)
    floatingURLBar.dismiss()
    let closing = currentWorkspace
    let closingVC = currentWorkspaceVC
    let closingIndex = focusedWorkspaceIndex
    stashClosedWorkspace(closing)

    for column in closing.columns {
      for pane in column.panes {
        pane.terminalView?.keepSurfaceAlive = false
        clearFocusBorder(pane)
        // Pair with the per-pane close path so a workspace-level
        // teardown is also silent. WKWebView keeps active media
        // playing past view detachment until its content process
        // releases.
        pane.browserView?.webView.pauseAllMediaPlayback(completionHandler: nil)
        // Mirror `removePane` so extensions see `chrome.tabs.onRemoved`
        // for every browser pane that goes down with the workspace —
        // bridges left in `tabBridgesByPaneID` would otherwise leak
        // identity until the next launch.
        pane.browserView?.closeAllPopups()
        ExtensionController.shared.notifyTabClosed(pane)
      }
    }

    flushRecentlyClosed(in: closing)

    if workspaces.count == 1 {
      // Defensive fallback: the public entry already routes the
      // last-workspace case to `NSApp.terminate` before any teardown, so
      // this only fires if the count collapsed to one mid-flight. Quit
      // rather than `workspaces.remove(at:)` — emptying the model would
      // trip `currentWorkspace`'s `precondition(!workspaces.isEmpty, …)`
      // on any callback (responder chain, menu validation, layout) that
      // lands before the process exits.
      NSApp.terminate(nil)
      return
    }

    workspaces.remove(at: closingIndex)
    workspaceVCs.remove(at: closingIndex)

    let newIndex = min(closingIndex, workspaces.count - 1)
    focusedWorkspaceIndex = newIndex
    let toVC = workspaceVCs[newIndex]

    // Direction: closing index 0 contracts toward top (slide up). Any
    // higher index slides down, revealing what was above it.
    let slidingUp = closingIndex == 0
    // The last-workspace branch above already returned, so this
    // toast only fires when there's a remaining workspace to land on.
    showToast("Close Workspace")

    animateSlide(
      fromVC: closingVC, toVC: toVC, slidingUp: slidingUp,
      completion: { [weak self] in self?.restoreFocusInCurrentWorkspace() },
      cleanUp: {
        closingVC.view.removeFromSuperview()
        closingVC.removeFromParent()
      })
  }

  /// Close a workspace by index. Current-workspace closes route to
  /// `closeCurrentWorkspace` for the existing slide animation;
  /// non-current closes tear the workspace's view down without
  /// animating since the user can't see it on screen anyway —
  /// switching to a workspace just to dismiss it would burn a
  /// no-information slide.
  public func closeWorkspace(at index: Int) {
    guard workspaces.indices.contains(index) else { return }
    if index == focusedWorkspaceIndex {
      closeCurrentWorkspace()
      return
    }
    let closing = workspaces[index]
    if workspaceNeedsCloseConfirm(closing) {
      presentCloseConfirmation(
        messageText: "Close this workspace?",
        informativeText: "One or more panes in this workspace have running processes."
      ) { [weak self] in self?.performCloseWorkspace(closing) }
      return
    }
    performCloseWorkspace(closing)
  }

  // Closes `closing` without asking, for callers that have confirmed
  // already. The current workspace takes its animated path; any other
  // can't be the last one (the focused workspace always remains), so
  // unlike `closeCurrentWorkspace` it never needs the quit path. The
  // target is re-resolved by identity rather than a captured index: the
  // confirmation sheet is async and a programmatic close (control
  // socket / `open` URL) could shift indices while it's up, which would
  // otherwise close the wrong workspace.
  func performCloseWorkspace(_ closing: WorkspaceModel) {
    if closing === currentWorkspace {
      performCloseCurrentWorkspace()
      return
    }
    guard let index = workspaces.firstIndex(where: { $0 === closing }) else { return }
    let closingVC = workspaceVCs[index]
    logger.info(
      "closeWorkspace(at:\(index)) non-current: focused=\(self.focusedWorkspaceIndex) wsCount=\(self.workspaces.count)"
    )
    stashClosedWorkspace(closing)

    for column in closing.columns {
      for pane in column.panes {
        pane.terminalView?.keepSurfaceAlive = false
        clearFocusBorder(pane)
        pane.browserView?.webView.pauseAllMediaPlayback(completionHandler: nil)
        pane.browserView?.closeAllPopups()
        ExtensionController.shared.notifyTabClosed(pane)
      }
    }
    flushRecentlyClosed(in: closing)

    workspaces.remove(at: index)
    workspaceVCs.remove(at: index)
    closingVC.view.removeFromSuperview()
    closingVC.removeFromParent()

    // Closing a workspace at a smaller index shifts the focused
    // workspace one slot to the left in the array even though its
    // identity hasn't changed.
    if index < focusedWorkspaceIndex {
      focusedWorkspaceIndex -= 1
    }
    showToast("Close Workspace")
    notifySidebarWorklaneDidChange()
  }

  /// Keep `workspace` for ``reopenClosedWorkspace()``. Called before the
  /// close tears its panes down, since a page's back/forward list can
  /// only be read off a live web view. Private workspaces are left out
  /// for the reason they never reach the session file, and an emptied
  /// one leaves nothing to keep: a workspace closed with its last pane
  /// is kept by `removePane` before that pane goes.
  func stashClosedWorkspace(_ workspace: WorkspaceModel) {
    guard !workspace.isPrivate,
      let index = workspaces.firstIndex(where: { $0 === workspace })
    else { return }
    // Other workspaces recorded their anchor when they were switched
    // away from.
    if workspace === currentWorkspace { noteScrollAnchor(of: currentWorkspaceVC) }
    guard
      let state = captureWorkspaceState(
        workspace,
        captureScrollback: PreferencesStore.shared.preferences.restoresTerminalScrollback)
    else { return }
    if recentlyClosedWorkspaces.count >= Self.maxRecentlyClosedWorkspaces {
      // Its scrollback captures would otherwise sit on disk until the
      // next quit prunes them, holding whatever the terminals showed.
      let evicted = recentlyClosedWorkspaces.removeFirst().state
      for id in evicted.columns.flatMap(\.panes).compactMap(\.terminalScrollbackID) {
        if let url = ScrollbackStore.default.fileURL(id: id) {
          try? FileManager.default.removeItem(at: url)
        }
      }
    }
    recentlyClosedWorkspaces.append(
      ClosedWorkspace(
        state: state, previousId: workspaces[safe: index - 1]?.id, index: index))
  }

  /// Bring back the most recently closed workspace at its old position
  /// and slide to it. It comes back as a relaunch brings it back: its
  /// pages wait suspended with their back/forward lists until reloaded,
  /// and its terminals start fresh shells in their last directories.
  func reopenClosedWorkspace() {
    guard let closed = recentlyClosedWorkspaces.popLast() else { return }
    logger.info(
      "reopenClosedWorkspace: index=\(closed.index) focused=\(self.focusedWorkspaceIndex) wsCount=\(self.workspaces.count)"
    )
    dismissAllFindSessions(in: currentWorkspace)
    floatingURLBar.dismiss()

    let outgoing = currentWorkspace
    noteScrollAnchor(of: currentWorkspaceVC)
    preserveSurfaces(in: outgoing)
    clearAllFocusBorders(in: outgoing)
    let fromVC = currentWorkspaceVC
    let previousFocusedIndex = focusedWorkspaceIndex

    let state = closed.state
    let colIdx = min(max(state.focusedColumnIndex, 0), state.columns.count - 1)
    let livePane = state.columns[safe: colIdx].map { (colIdx, $0.focusedPaneIndex) }
    let insertIndex =
      closed.previousId.flatMap { id in workspaces.firstIndex { $0.id == id } }.map { $0 + 1 }
      ?? min(closed.index, workspaces.count)
    buildWorkspace(from: state, at: insertIndex, livePane: livePane)
    let toVC = workspaceVCs[insertIndex]
    installWorkspaceView(toVC, makeCurrent: false)
    showToast("Reopen Closed Workspace")

    // Same spatial convention as `createWorkspace`.
    let slidingUp = insertIndex > previousFocusedIndex
    animateSlide(fromVC: fromVC, toVC: toVC, slidingUp: slidingUp) { [weak self] in
      self?.restoreFocusInCurrentWorkspace()
    }
  }

  // MARK: - Reorder workspaces

  /// Rewrite `workspaces` / `workspaceVCs` so they appear in the
  /// order given by `orderedIds`. The focused workspace tracks its
  /// own identity through the shuffle (the index moves to wherever
  /// its id lands in the new order). Ids that don't currently
  /// resolve to a workspace are silently skipped — a stale id from
  /// a concurrent reload shouldn't error out the whole reorder.
  ///
  /// Used by the worklane sidebar's drag-reorder path. Accent
  /// colors are derived from position, so callers see them swap to
  /// match the new ordering on the next reload.
  public func reorderWorkspaces(orderedIds: [ULID]) {
    // Reject duplicate ids up front. The downstream compactMap would
    // resolve a duplicate to the same workspace twice and silently
    // drop a different one to keep `count` matching — `workspaces`
    // and `workspaceVCs` stay in sync with each other but lose a
    // workspace from the live tree.
    guard Set(orderedIds).count == orderedIds.count else {
      logger.warning(
        "[workspaces/reorder] duplicate ids in input count=\(orderedIds.count, privacy: .public)")
      return
    }
    let live = Dictionary(uniqueKeysWithValues: zip(workspaces.map(\.id), workspaces))
    let liveVCs = Dictionary(uniqueKeysWithValues: zip(workspaces.map(\.id), workspaceVCs))
    let resolved = orderedIds.compactMap { live[$0] }
    // Defence-in-depth: if every id was unknown nothing happens.
    // Bail before the parallel rewrite so the two arrays can't
    // get out of sync with each other.
    guard !resolved.isEmpty, resolved.count == workspaces.count else {
      logger.warning(
        """
        [workspaces/reorder] count mismatch: \
        ordered=\(orderedIds.count, privacy: .public) \
        live=\(self.workspaces.count, privacy: .public) \
        resolved=\(resolved.count, privacy: .public)
        """)
      return
    }
    // No-op when the order isn't actually changing — saves a
    // pointless reload and lets the worklane diff fall through to
    // its normal paths.
    if resolved.map(\.id) == workspaces.map(\.id) { return }

    let focusedId = workspaces[safe: focusedWorkspaceIndex]?.id
    workspaces = resolved
    workspaceVCs = orderedIds.compactMap { liveVCs[$0] }
    if let focusedId,
      let newIndex = workspaces.firstIndex(where: { $0.id == focusedId })
    {
      focusedWorkspaceIndex = newIndex
    }
    notifySidebarWorklaneDidChange()
  }

  // MARK: - Move pane across workspaces

  /// Cross-workspace drag entry point. Resolves the pane by id —
  /// importantly, does NOT call `focusPane(id:)` first. Going via
  /// focusPane would start a `switchWorkspace` animation and then
  /// our own slide animation immediately afterwards, and the two
  /// races blank out the pane area when the source ws happens to
  /// be off-screen at drop time. Used by the worklane sidebar's
  /// pane drop handler; palette / IPC callers still go through
  /// the focused-pane variant below.
  public func movePane(
    _ paneId: ULID, toWorkspaceId targetId: ULID, position: Int? = nil
  ) {
    logger.info("movePane(paneId:toWorkspaceId) entry")
    guard let loc = locatePane(id: paneId),
      let target = workspaces.firstIndex(where: { $0.id == targetId })
    else {
      logger.debug("movePane(paneId:) guard failed")
      return
    }
    performCrossWorkspaceMove(
      sourceIndex: loc.workspaceIndex,
      sourceColumnIndex: loc.columnIndex,
      sourcePaneIndex: loc.paneIndex,
      target: target,
      position: position)
  }

  /// Move the focused pane into the target workspace as a new
  /// single-pane column. `position` chooses the insertion index in
  /// the target's `columns` (`nil` = append at the trailing edge,
  /// the historical behaviour palette / IPC callers rely on); the
  /// worklane drag-drop path passes an explicit index resolved
  /// from the drop target. The pane's surface is preserved across
  /// the move; if the source column / workspace is left empty, it
  /// collapses per the standard invariants.
  public func movePane(toWorkspaceId id: ULID, position: Int? = nil) {
    logger.info("movePane(toWorkspaceId) entry: focused=\(self.focusedWorkspaceIndex)")
    guard let target = workspaces.firstIndex(where: { $0.id == id }),
      let column = columns[safe: focusedColumnIndex],
      let pane = column.focusedPane,
      let paneIndex = column.panes.firstIndex(where: { $0.id == pane.id })
    else {
      logger.debug("movePane guard failed")
      return
    }
    performCrossWorkspaceMove(
      sourceIndex: focusedWorkspaceIndex,
      sourceColumnIndex: focusedColumnIndex,
      sourcePaneIndex: paneIndex,
      target: target,
      position: position)
  }

  /// Shared implementation for both focused-pane and id-based
  /// cross-workspace moves. `sourceIndex` / `sourceColumnIndex` /
  /// `sourcePaneIndex` identify the pane to relocate; `target`
  /// identifies the destination workspace's array position and
  /// `position` chooses the column-insert index inside it.
  private func performCrossWorkspaceMove(
    sourceIndex: Int,
    sourceColumnIndex: Int,
    sourcePaneIndex: Int,
    target: Int,
    position: Int?
  ) {
    let sourceWs = workspaces[sourceIndex]
    let sourceVC = workspaceVCs[sourceIndex]
    let column = sourceWs.columns[sourceColumnIndex]
    let pane = column.panes[sourcePaneIndex]
    // Snapshot the entry-point focused workspace once. The remove
    // path further down may have to re-anchor
    // `focusedWorkspaceIndex` so observers reading
    // `workspaces[focusedWorkspaceIndex]` while we mutate the array
    // don't crash with an out-of-range subscript; the *original*
    // index is still the right signal for downstream "was the
    // source currently visible?" branching (slide animation,
    // scroll anchor).
    let originalFocusedIndex = focusedWorkspaceIndex
    // Dismissals only matter for the currently-visible workspace.
    // For a sidebar drag where the dragged pane sits in a background
    // workspace, there's no find bar / URL bar suggestion to chase.
    if sourceIndex == originalFocusedIndex {
      dismissAllFindSessions(in: sourceWs)
      floatingURLBar.dismiss()
    }
    // Block cross-private-boundary moves: a `WKWebView`'s
    // `WKWebsiteDataStore` is bound at construction time, so
    // moving a pane across the boundary would either leak the
    // public profile's cookies into a private workspace's UI
    // (public → private) or strand a still-ephemeral webView
    // inside a public workspace (private → public). Both shapes
    // mean the dotted/solid focus border stops mirroring the
    // actual storage scope. Surfacing as a no-op + log is safer
    // than reconstructing the webView mid-move (which loses back/
    // forward and any in-flight state). Reopen the URL with
    // ⌘N / ⌘⇧N in the desired workspace instead.
    let sourceIsPrivate = sourceWs.isPrivate
    if sourceIsPrivate != workspaces[target].isPrivate {
      logger.error(
        "movePane blocked: cross-private-boundary move (source=\(sourceIsPrivate ? "private" : "public", privacy: .public), target=\(self.workspaces[target].isPrivate ? "private" : "public", privacy: .public))"
      )
      showCrossPrivateBoundaryToast()
      return
    }

    // Before the column comes out, while its frames are the ones the
    // origin was scrolled against. Only when source is currently visible:
    // a background source's anchor was recorded when it was left.
    if sourceIndex == originalFocusedIndex {
      noteScrollAnchor(of: sourceVC)
    }
    preserveSurfaces(in: sourceWs)

    // Blanket-clear focus borders on both sides so neither workspace's
    // stray pane keeps a border visible while the slide is animating,
    // matching the convention used by `switchWorkspace`.
    clearAllFocusBorders(in: sourceWs)
    clearAllFocusBorders(in: workspaces[target])

    // The pane was as wide as the column it leaves, so the column it
    // lands in takes that column's share rather than the default.
    let sourceWidth = column.widthFraction
    let sourceWasFolded = column.isFolded

    // 1. Detach pane from source column.
    clearFocusBorder(pane)
    pane.containerView.removeFromSuperview()
    column.panes.remove(at: sourcePaneIndex)

    var adjustedTarget = target
    var sourceDestroyed = false
    let isSameWs = sourceIndex == target
    let sourceColumnWasRemoved = column.panes.isEmpty

    if column.panes.isEmpty {
      // Source column empty → remove it (propagate to workspace removal).
      // If it was pinned, drop its overlay constraints first; the source
      // VC's leading inset is recomputed at the end of this branch so the
      // freed pin reserve doesn't linger.
      releasePinnedOverlay(column)
      column.containerView.removeFromSuperview()
      sourceWs.columns.removeAll { $0 === column }

      if sourceWs.columns.isEmpty {
        if isSameWs {
          // Same-workspace move drained the workspace's only
          // column. The new column we're about to insert keeps the
          // workspace alive — tearing it down here and recreating
          // would lose the array slot, so leave the workspace in
          // place with `columns == []` until the insert reseeds it.
        } else {
          workspaces.remove(at: sourceIndex)
          workspaceVCs.remove(at: sourceIndex)
          sourceDestroyed = true
          if adjustedTarget > sourceIndex { adjustedTarget -= 1 }
          // Re-anchor `focusedWorkspaceIndex` immediately. The
          // remainder of this method still has to detach the
          // moved pane, build the destination column, and rebuild
          // the target stack view — every one of those AppKit-
          // level mutations can fire a synchronous notification
          // that walks the responder chain back into observers
          // reading `workspaces[focusedWorkspaceIndex]` (the
          // worklane's `outlineViewSelectionDidChange` →
          // `focusPane(id:)` → `switchWorkspace` chain was the
          // first symptom). Leaving the index pointing at the
          // just-removed slot leaves a half-completed array
          // visible to those observers and crashes them with an
          // out-of-range subscript. The final adjustment below
          // (`focusedWorkspaceIndex = adjustedTarget`) is
          // idempotent so this preliminary re-anchor doesn't
          // double-write.
          if focusedWorkspaceIndex >= workspaces.count {
            focusedWorkspaceIndex = max(0, workspaces.count - 1)
          } else if sourceIndex < focusedWorkspaceIndex {
            focusedWorkspaceIndex -= 1
          }
        }
      } else {
        sourceWs.focusedColumnIndex = min(sourceWs.focusedColumnIndex, sourceWs.columns.count - 1)
        // Rebuild source VC's stackView to drop the removed column's handle.
        rebuildStackView(in: sourceVC)
      }
      // Recompute the source workspace's leading inset so a freed pin
      // reserve collapses. Skipped when the source VC was destroyed.
      if !sourceDestroyed {
        applyLeadingInset(in: sourceVC)
      }
    } else {
      column.focusedPaneIndex = min(sourcePaneIndex, column.panes.count - 1)
      rebuildColumnView(column: column)
    }

    // 2. Build a new single-pane column in the target workspace.
    let (newColumn, _) = makeColumn(around: pane, fraction: sourceWidth)

    let targetWs = workspaces[adjustedTarget]
    let targetVC = workspaceVCs[adjustedTarget]
    // Same-workspace splits where source column collapsed shrink
    // the target columns array on the same axis the drop position
    // refers to: the worklane resolves the position against the
    // pre-remove array, so a drop landing to the right of the
    // departing column slot has to shift left by one to keep
    // pointing at the same visual gap.
    let adjustedPosition: Int?
    if isSameWs, sourceColumnWasRemoved, let rawPos = position,
      sourceColumnIndex < rawPos
    {
      adjustedPosition = rawPos - 1
    } else {
      adjustedPosition = position
    }
    let insertIndex = min(
      max(adjustedPosition ?? targetWs.columns.count, 0),
      targetWs.columns.count)
    targetWs.columns.insert(newColumn, at: insertIndex)
    targetWs.focusedColumnIndex = insertIndex
    ensureProgressBarAttached(pane: pane, in: newColumn)

    rebuildStackView(in: targetVC)

    // Match `addColumn`: pin the new column's height to the target
    // workspace stack so the layout is never ambiguous, and store the
    // constraint on the column model so the gap preset can rewrite it
    // live. Skipping this leaves the height up to AppKit's
    // ambiguity-resolution fallback and produces an arbitrary value
    // on mid-session moves. **Activation must follow
    // `rebuildStackView(in: targetVC)`** so both anchor ends share a
    // common ancestor before the constraint engine sees them — the
    // same NSInternalInconsistencyException risk `addColumn`
    // documents at its own heightPin call site applies here, and the
    // pre-rebuild placement that the original landing of this code
    // used to do was silently dropping the heightPin without raising
    // (likely because the orphan `containerView` left the engine in
    // an unsatisfiable state), starving the new column of a usable
    // height and freezing every cross-workspace move into a blank
    // viewport.
    let heightPin = newColumn.containerView.heightAnchor.constraint(
      equalTo: targetVC.stackView.heightAnchor,
      constant: -(WorkspaceViewController.outerMargin * 2)
    )
    heightPin.isActive = true
    newColumn.heightPin = heightPin

    // A pane out of a folded column comes back the way unfold brings
    // one back: its surface skipped every resize while hidden, and kept
    // whatever focus it had when the column folded.
    if sourceWasFolded {
      targetVC.view.layoutSubtreeIfNeeded()
      pane.terminalView?.clearSurfaceFocus()
      pane.terminalView?.resyncSurfaceSize()
    }

    let toastLabel =
      isSameWs
      ? "Move Pane"
      : "Move Pane to \(workspaces[adjustedTarget].displayName(at: adjustedTarget))"
    if sourceIndex == originalFocusedIndex, !isSameWs {
      // Cross-workspace move from the currently visible workspace —
      // run the slide animation that palette / IPC `Move Pane`
      // actions use, then shift focus over to the new pane.
      focusedWorkspaceIndex = adjustedTarget
      showToast(toastLabel)
      // Direction uses pre-adjustment target vs. sourceIndex — stable even
      // when source was destroyed (its removal doesn't change this comparison).
      let slidingUp = target > sourceIndex
      animateSlide(
        fromVC: sourceVC, toVC: targetVC, slidingUp: slidingUp,
        completion: { [weak self] in self?.setFocus(columnIndex: insertIndex, paneIndex: 0) },
        cleanUp: {
          if sourceDestroyed {
            sourceVC.view.removeFromSuperview()
            sourceVC.removeFromParent()
          }
        })
    } else if isSameWs {
      // Same-workspace move (in-place column split). No slide:
      // source and target VCs are the same view, and the user's
      // viewport isn't switching workspaces. Re-focus on the new
      // column so the moved pane stays the active surface.
      showToast(toastLabel)
      if sourceIndex == originalFocusedIndex {
        setFocus(columnIndex: insertIndex, paneIndex: 0)
      } else {
        notifySidebarWorklaneDidChange()
      }
    } else {
      // Source was off-screen (sidebar drag from a background
      // workspace). Skip the slide animation entirely — sliding an
      // off-screen source onto the visible workspace and back would
      // blank the pane area, and the user's view isn't changing
      // workspaces anyway. Keep focus on whatever workspace was
      // already current, and with it the visible workspace's live
      // scroll offset, which is the authoritative state.
      if sourceDestroyed {
        sourceVC.view.removeFromSuperview()
        sourceVC.removeFromParent()
      }
      // No focus re-resolve here: when `sourceDestroyed` is true the
      // remove-source block above already shifted
      // `focusedWorkspaceIndex` to keep pointing at the same
      // workspace identity (the snapshot+`firstIndex` dance the old
      // code did is now redundant with that sync re-anchor).
      // When target = current, the new column is now sitting in the
      // visible workspace. Refocus on it so the drop lands the user
      // on the moved pane. When target != current, the new column
      // lives in a background workspace; the next switch to it picks
      // up the seeded focused index.
      if adjustedTarget == focusedWorkspaceIndex {
        setFocus(columnIndex: insertIndex, paneIndex: 0)
      } else {
        notifySidebarWorklaneDidChange()
      }
      showToast(toastLabel)
    }
  }

  // MARK: - Move column across workspaces

  /// Move the focused column to another workspace, keeping its panes,
  /// height ratios, and fold state intact. `nil` position appends at the
  /// trailing edge (palette / menu default).
  public func moveColumn(toWorkspaceId id: ULID, position: Int? = nil) {
    guard let target = workspaces.firstIndex(where: { $0.id == id }),
      columns[safe: focusedColumnIndex] != nil
    else { return }
    performCrossWorkspaceColumnMove(
      sourceIndex: focusedWorkspaceIndex,
      sourceColumnIndex: focusedColumnIndex,
      target: target,
      position: position)
  }

  /// Id-based variant for the worklane menu / drag-drop, which name a
  /// column that may not be focused (or even in the current workspace).
  public func moveColumn(
    _ columnId: ULID, toWorkspaceId targetId: ULID, position: Int? = nil
  ) {
    guard let loc = locateColumnLocation(id: columnId),
      let target = workspaces.firstIndex(where: { $0.id == targetId })
    else { return }
    performCrossWorkspaceColumnMove(
      sourceIndex: loc.workspaceIndex,
      sourceColumnIndex: loc.columnIndex,
      target: target,
      position: position)
  }

  /// Relocate a whole column across workspaces. Mirrors
  /// ``performCrossWorkspaceMove`` but reparents the column's
  /// `containerView` intact instead of splitting a pane out — the panes,
  /// their height ratios, and a folded strip all travel together. A
  /// pinned column is unpinned first (the pin overlay is per-workspace),
  /// matching how moving a pane out of a pinned column drops the pin.
  private func performCrossWorkspaceColumnMove(
    sourceIndex: Int, sourceColumnIndex: Int, target: Int, position: Int?
  ) {
    let sourceWs = workspaces[sourceIndex]
    let sourceVC = workspaceVCs[sourceIndex]
    let column = sourceWs.columns[sourceColumnIndex]
    let originalFocusedIndex = focusedWorkspaceIndex
    let isSameWs = sourceIndex == target

    if sourceIndex == originalFocusedIndex {
      dismissAllFindSessions(in: sourceWs)
      floatingURLBar.dismiss()
    }
    if sourceWs.isPrivate != workspaces[target].isPrivate {
      logger.error("moveColumn blocked: cross-private-boundary move")
      showCrossPrivateBoundaryToast()
      return
    }
    if sourceIndex == originalFocusedIndex {
      noteScrollAnchor(of: sourceVC)
    }
    preserveSurfaces(in: sourceWs)
    clearAllFocusBorders(in: sourceWs)
    clearAllFocusBorders(in: workspaces[target])

    // 1. Detach the whole column from the source workspace. A pinned
    // column lives in the source overlay, so tear that down first
    // (vc-agnostic) and recompute the source inset once the column is
    // out so the freed pin reserve collapses.
    let wasPinned = column.isPinned
    if wasPinned { releasePinnedOverlay(column) }
    column.heightPin?.isActive = false
    column.containerView.removeFromSuperview()
    sourceWs.columns.remove(at: sourceColumnIndex)

    var adjustedTarget = target
    var sourceDestroyed = false
    if sourceWs.columns.isEmpty {
      if isSameWs {
        // Drained but reseeded by the insert below — leave the empty
        // workspace in place rather than tearing it down and back up.
      } else {
        workspaces.remove(at: sourceIndex)
        workspaceVCs.remove(at: sourceIndex)
        sourceDestroyed = true
        if adjustedTarget > sourceIndex { adjustedTarget -= 1 }
        // Re-anchor the focused index before further AppKit mutations
        // fire observers (same rationale as `performCrossWorkspaceMove`).
        if focusedWorkspaceIndex >= workspaces.count {
          focusedWorkspaceIndex = max(0, workspaces.count - 1)
        } else if sourceIndex < focusedWorkspaceIndex {
          focusedWorkspaceIndex -= 1
        }
      }
    } else {
      sourceWs.focusedColumnIndex = min(
        sourceWs.focusedColumnIndex, sourceWs.columns.count - 1)
      rebuildStackView(in: sourceVC)
      if wasPinned { applyLeadingInset(in: sourceVC) }
    }

    // 2. Insert the column into the target workspace.
    let targetWs = workspaces[adjustedTarget]
    let targetVC = workspaceVCs[adjustedTarget]
    let adjustedPosition: Int?
    if isSameWs, let rawPos = position, sourceColumnIndex < rawPos {
      adjustedPosition = rawPos - 1
    } else {
      adjustedPosition = position
    }
    let insertIndex = min(
      max(adjustedPosition ?? targetWs.columns.count, 0), targetWs.columns.count)
    targetWs.columns.insert(column, at: insertIndex)
    targetWs.focusedColumnIndex = insertIndex

    rebuildStackView(in: targetVC)
    // Re-pin the column's height to the target stack, after the rebuild
    // so both anchors share an ancestor (the same
    // NSInternalInconsistencyException risk `performCrossWorkspaceMove`
    // documents at its heightPin call site).
    let heightPin = column.containerView.heightAnchor.constraint(
      equalTo: targetVC.stackView.heightAnchor,
      constant: -(WorkspaceViewController.outerMargin * 2))
    heightPin.isActive = true
    column.heightPin = heightPin

    let toastLabel =
      isSameWs
      ? "Move Column"
      : "Move Column to \(workspaces[adjustedTarget].displayName(at: adjustedTarget))"
    let paneIndex = column.focusedPaneIndex
    if sourceIndex == originalFocusedIndex, !isSameWs {
      focusedWorkspaceIndex = adjustedTarget
      showToast(toastLabel)
      let slidingUp = target > sourceIndex
      animateSlide(
        fromVC: sourceVC, toVC: targetVC, slidingUp: slidingUp,
        completion: { [weak self] in
          self?.setFocus(columnIndex: insertIndex, paneIndex: paneIndex)
        },
        cleanUp: {
          if sourceDestroyed {
            sourceVC.view.removeFromSuperview()
            sourceVC.removeFromParent()
          }
        })
    } else if isSameWs {
      showToast(toastLabel)
      if sourceIndex == originalFocusedIndex {
        setFocus(columnIndex: insertIndex, paneIndex: paneIndex)
      } else {
        notifySidebarWorklaneDidChange()
      }
    } else {
      if sourceDestroyed {
        sourceVC.view.removeFromSuperview()
        sourceVC.removeFromParent()
      }
      if adjustedTarget == focusedWorkspaceIndex {
        setFocus(columnIndex: insertIndex, paneIndex: paneIndex)
      } else {
        notifySidebarWorklaneDidChange()
      }
      showToast(toastLabel)
    }
  }

  // MARK: - Move pane into a specific column

  /// Move a pane into the column identified by `targetColumnId`.
  /// Covers three drop shapes the worklane drag-drop path resolves
  /// the same way: in-column reorder (source column == target
  /// column), cross-column move within the same workspace, and
  /// cross-workspace column merge. `position` is the pane index
  /// inside the target column where the moved pane should land
  /// (`nil` = append at the trailing edge).
  ///
  /// Private boundary applies the same way as the workspace-level
  /// variant — moves whose source and target workspaces disagree on
  /// `isPrivate` are rejected with the shared toast, since the
  /// pane's `WKWebsiteDataStore` is bound at construction time and
  /// can't switch profiles mid-flight.
  public func movePane(
    _ paneId: ULID, toColumnId targetColumnId: ULID, position: Int? = nil
  ) {
    logger.info("movePane(paneId:toColumnId) entry")
    guard let loc = locatePane(id: paneId) else {
      logger.debug("movePane(toColumnId:) guard failed: pane not found")
      return
    }
    var targetWsIdx: Int?
    var targetColIdx: Int?
    for (wsIdx, ws) in workspaces.enumerated() {
      if let colIdx = ws.columns.firstIndex(where: { $0.id == targetColumnId }) {
        targetWsIdx = wsIdx
        targetColIdx = colIdx
        break
      }
    }
    guard let targetWsIdx, let targetColIdx else {
      logger.debug("movePane(toColumnId:) guard failed: target column not found")
      return
    }

    let sourceWs = workspaces[loc.workspaceIndex]
    let sourceColumn = sourceWs.columns[loc.columnIndex]
    let pane = sourceColumn.panes[loc.paneIndex]
    let targetWs = workspaces[targetWsIdx]
    let targetColumn = targetWs.columns[targetColIdx]

    if sourceColumn === targetColumn {
      reorderPaneWithinColumn(
        pane: pane, column: sourceColumn,
        sourceWsIndex: loc.workspaceIndex,
        sourceColumnIndex: loc.columnIndex,
        sourcePaneIndex: loc.paneIndex,
        position: position)
      return
    }

    mergePaneIntoColumn(
      pane: pane,
      sourceWs: sourceWs, sourceWsIndex: loc.workspaceIndex,
      sourceColumn: sourceColumn, sourceColumnIndex: loc.columnIndex,
      sourcePaneIndex: loc.paneIndex,
      targetWs: targetWs, targetWsIndex: targetWsIdx,
      targetColumn: targetColumn, targetColumnIndex: targetColIdx,
      position: position)
  }

  /// In-column reorder branch of `movePane(_:toColumnId:position:)`.
  /// `position` is the post-insert pane index the caller wants the
  /// moved pane to land at; the actual array op happens
  /// remove-then-insert, so we shift the index by one when the
  /// source sits before the target slot.
  private func reorderPaneWithinColumn(
    pane: PaneModel, column: ColumnModel,
    sourceWsIndex: Int, sourceColumnIndex: Int,
    sourcePaneIndex: Int, position: Int?
  ) {
    let oldIdx = sourcePaneIndex
    let rawPosition = position ?? column.panes.count
    let adjusted = oldIdx < rawPosition ? rawPosition - 1 : rawPosition
    let clamped = min(max(adjusted, 0), column.panes.count - 1)
    if clamped == oldIdx {
      // Drag callers route through `isNoOpAction` first, so a same-
      // slot drop here implies a palette / IPC caller passed a
      // position that resolves to the source's own index — likely a
      // bug worth catching in Console.
      logger.warning(
        "[workspaces/move] reorderPaneWithinColumn no-op same-position drop")
      return
    }
    // Dismiss find / URL bar suggestion popovers before the column
    // rebuild. The pane stays attached but pane frames slide, and a
    // popover anchored to the old slot would otherwise hover at a
    // stale screen position.
    if sourceWsIndex == focusedWorkspaceIndex {
      dismissAllFindSessions(in: workspaces[sourceWsIndex])
      floatingURLBar.dismiss()
    }
    column.panes.remove(at: oldIdx)
    column.panes.insert(pane, at: clamped)
    column.focusedPaneIndex = clamped
    rebuildColumnView(column: column)
    if sourceWsIndex == focusedWorkspaceIndex {
      setFocus(columnIndex: sourceColumnIndex, paneIndex: clamped, scroll: false)
    }
    showToast("Move Pane")
    notifySidebarWorklaneDidChange()
  }

  /// Cross-column branch of `movePane(_:toColumnId:position:)`.
  /// Handles same-workspace column merge and cross-workspace
  /// column merge identically; the only diverging behaviour is the
  /// toast wording and whether the source workspace tears down
  /// when it's left empty.
  private func mergePaneIntoColumn(
    pane: PaneModel,
    sourceWs: WorkspaceModel, sourceWsIndex: Int,
    sourceColumn: ColumnModel, sourceColumnIndex: Int,
    sourcePaneIndex: Int,
    targetWs: WorkspaceModel, targetWsIndex: Int,
    targetColumn _: ColumnModel, targetColumnIndex: Int,
    position: Int?
  ) {
    // Cross-private boundary guard — matches the diagnostic shape
    // `performCrossWorkspaceMove` emits so source / target flags
    // are readable side-by-side in Console.app.
    if sourceWs.isPrivate != targetWs.isPrivate {
      logger.error(
        "movePane(toColumnId:) blocked: cross-private-boundary move (source=\(sourceWs.isPrivate ? "private" : "public", privacy: .public), target=\(targetWs.isPrivate ? "private" : "public", privacy: .public))"
      )
      showCrossPrivateBoundaryToast()
      return
    }

    let sourceVC = workspaceVCs[sourceWsIndex]
    // Snapshot the "source was visible at drop time" flag before
    // any array mutation shifts indices around. Later branches use
    // this to decide whether the user needs a slide animation: a
    // background-source drop keeps the viewport still, while a
    // current-source drop has to travel to the target workspace.
    let sourceWasCurrent = sourceWsIndex == focusedWorkspaceIndex
    if sourceWasCurrent {
      dismissAllFindSessions(in: sourceWs)
      floatingURLBar.dismiss()
      noteScrollAnchor(of: sourceVC)
    }
    preserveSurfaces(in: sourceWs)
    if targetWs.id != sourceWs.id {
      preserveSurfaces(in: targetWs)
    }
    clearAllFocusBorders(in: sourceWs)
    if targetWs.id != sourceWs.id {
      clearAllFocusBorders(in: targetWs)
    }

    // Snapshot the focused workspace's identity so any source-side
    // cleanup that shifts array indices doesn't leave the focus
    // pointing at the wrong workspace.
    let focusedWsId = workspaces[safe: focusedWorkspaceIndex]?.id

    // 1. Detach pane from source column.
    clearFocusBorder(pane)
    pane.containerView.removeFromSuperview()
    sourceColumn.panes.remove(at: sourcePaneIndex)

    var adjustedTargetWsIdx = targetWsIndex
    var adjustedTargetColIdx = targetColumnIndex
    var sourceWsDestroyed = false

    if sourceColumn.panes.isEmpty {
      sourceColumn.containerView.removeFromSuperview()
      sourceWs.columns.removeAll { $0 === sourceColumn }
      // If target column lived in the same workspace and at a
      // higher index than the just-removed source column, the
      // target's array slot shifted left by one.
      if targetWs.id == sourceWs.id, sourceColumnIndex < adjustedTargetColIdx {
        adjustedTargetColIdx -= 1
      }
      if sourceWs.columns.isEmpty {
        workspaces.remove(at: sourceWsIndex)
        workspaceVCs.remove(at: sourceWsIndex)
        sourceWsDestroyed = true
        if adjustedTargetWsIdx > sourceWsIndex {
          adjustedTargetWsIdx -= 1
        }
      } else {
        sourceWs.focusedColumnIndex = min(
          sourceWs.focusedColumnIndex, sourceWs.columns.count - 1)
        rebuildStackView(in: sourceVC)
      }
    } else {
      sourceColumn.focusedPaneIndex = min(
        sourcePaneIndex, sourceColumn.panes.count - 1)
      rebuildColumnView(column: sourceColumn)
    }

    // 2. Insert pane into target column. The moved pane's
    // `containerView` keeps its leading/trailing constraints intact
    // through `removeFromSuperview` because they reference the
    // column's superview anchors — `rebuildColumnView` rebinds them
    // to the new column's stackView when it re-inserts the pane.
    let liveTargetWs = workspaces[adjustedTargetWsIdx]
    let liveTargetColumn = liveTargetWs.columns[adjustedTargetColIdx]
    let insertIndex = min(
      max(position ?? liveTargetColumn.panes.count, 0),
      liveTargetColumn.panes.count)
    liveTargetColumn.panes.insert(pane, at: insertIndex)
    liveTargetColumn.focusedPaneIndex = insertIndex
    rebuildColumnView(column: liveTargetColumn)

    // 3. Re-resolve the focused workspace's index after any array
    // mutations and shift focus to the moved pane when the target
    // workspace is current.
    if let focusedWsId,
      let liveIdx = workspaces.firstIndex(where: { $0.id == focusedWsId })
    {
      focusedWorkspaceIndex = liveIdx
    } else {
      // The previously focused workspace was destroyed (only path:
      // source was current and source ws collapsed to empty).
      focusedWorkspaceIndex = adjustedTargetWsIdx
    }

    let isCrossWs = targetWs.id != sourceWs.id
    let toastLabel =
      isCrossWs
      ? "Move Pane to \(workspaces[adjustedTargetWsIdx].displayName(at: adjustedTargetWsIdx))"
      : "Move Pane"

    let targetVC = workspaceVCs[adjustedTargetWsIdx]
    if isCrossWs, sourceWasCurrent {
      // Cross-workspace merge that originated from the visible
      // workspace. Without a slide here the source VC's view
      // would already be off-screen (or detached) while the
      // target VC is still `isHidden = true`. The new-column
      // path runs `animateSlide` for the same reason. Reuse that
      // animation so the user's viewport visibly travels to the
      // destination workspace, and defer the VC tear-down to the
      // completion handler so the from-side stays paintable.
      //
      // The target becomes the current workspace before the slide, as
      // in `performCrossWorkspaceMove`: the completion's `setFocus` and
      // the layout passes that park every other workspace off screen both
      // go by `focusedWorkspaceIndex`.
      focusedWorkspaceIndex = adjustedTargetWsIdx
      showToast(toastLabel)
      let slidingUp = targetWsIndex > sourceWsIndex
      animateSlide(
        fromVC: sourceVC, toVC: targetVC, slidingUp: slidingUp,
        completion: { [weak self] in
          self?.setFocus(columnIndex: adjustedTargetColIdx, paneIndex: insertIndex)
        },
        cleanUp: {
          if sourceWsDestroyed {
            sourceVC.view.removeFromSuperview()
            sourceVC.removeFromParent()
          }
        })
      return
    }

    if sourceWsDestroyed {
      sourceVC.view.removeFromSuperview()
      sourceVC.removeFromParent()
    }
    showToast(toastLabel)
    if adjustedTargetWsIdx == focusedWorkspaceIndex {
      setFocus(columnIndex: adjustedTargetColIdx, paneIndex: insertIndex)
    } else {
      notifySidebarWorklaneDidChange()
    }
  }

  /// Shared rejection toast for cross-private-boundary pane moves.
  /// Both the drag-drop path (worklane sidebar fires this through
  /// `onCrossPrivateBoundaryAttempt`) and the palette / IPC path
  /// (`performCrossWorkspaceMove`) route through here so the
  /// wording stays in one place.
  public func showCrossPrivateBoundaryToast() {
    showToast("Can't move pane across the private boundary", style: .error)
  }

  // MARK: - Helpers

  /// Release stashed undo-close surfaces belonging to the given workspace.
  /// Called when that workspace is being torn down — their (colIdx, paneIdx)
  /// references would be meaningless once the workspace is gone. Stash
  /// entries owned by other workspaces are left alone so undo still works
  /// there after a switch.
  func flushRecentlyClosed(in workspace: WorkspaceModel) {
    recentlyClosed.removeAll { closed in
      guard closed.workspaceId == workspace.id else { return false }
      closed.timer.invalidate()
      closed.pane.terminalView?.releaseDetachedSurface()
      return true
    }
  }

  /// Restore focus to the current workspace's remembered pane position,
  /// clamping indices in case columns/panes were removed. Scrolling is
  /// suppressed so the position ``resolveLayout(in:)`` put the strip at
  /// isn't clobbered.
  func restoreFocusInCurrentWorkspace() {
    let ws = currentWorkspace
    logger.debug(
      "restoreFocusInCurrentWorkspace: wsId=\(String(describing: ws.id), privacy: .public) columns=\(ws.columns.count) wsFocusedCol=\(ws.focusedColumnIndex) wsIdx=\(self.focusedWorkspaceIndex)"
    )
    guard !ws.columns.isEmpty else { return }
    let colIdx = min(max(ws.focusedColumnIndex, 0), ws.columns.count - 1)
    let column = ws.columns[colIdx]
    let paneIdx = min(max(column.focusedPaneIndex, 0), column.panes.count - 1)
    logger.debug("restoreFocus → setFocus(col=\(colIdx), pane=\(paneIdx))")
    setFocus(columnIndex: colIdx, paneIndex: paneIdx, scroll: false)
  }

  /// Drop the focus border from every pane in `workspace`. Called before
  /// a workspace switch so that (a) the outgoing pane's border doesn't
  /// persist when we come back, and (b) the incoming workspace can start
  /// from a clean slate before `setFocus` re-applies on the current pane.
  /// Using the blanket sweep instead of relying on `setFocus`'s previous-
  /// pane logic makes the code resilient to any past state where a border
  /// ended up on a pane that no longer matches the computed `focusedPane`.
  func clearAllFocusBorders(in workspace: WorkspaceModel) {
    for column in workspace.columns {
      for pane in column.panes {
        clearFocusBorder(pane)
      }
    }
  }

  /// Mark all terminal surfaces in the workspace as "keep alive" so that
  /// detaching their container views from the stack view doesn't free the
  /// underlying ghostty surface. The flag is left sticky across workspace
  /// switches — it's overwritten only by the next `preserveSurfaces`
  /// call, `removePane` (flips false on explicit close), or
  /// `closeCurrentWorkspace` (flips false before final detach). That lets
  /// surfaces survive repeated switch cycles without leaking.
  func preserveSurfaces(in workspace: WorkspaceModel) {
    for column in workspace.columns {
      for pane in column.panes {
        pane.terminalView?.keepSurfaceAlive = true
      }
    }
  }

  // MARK: - Scroll anchor

  /// The part of `vc`'s document the user sees, as document x: from the
  /// clip view's origin, less a pinned sidebar on the leading side.
  ///
  /// Read off the origin as it is, without the hover-peek compensation
  /// taken out. Revealing a peek leaves the strip where it was on screen
  /// (the inset it adds and the compensation cancel), so this is the same
  /// band before, during and after one, and an anchor taken in a peek
  /// lands where it was seen once the sidebar is pinned or gone. The
  /// peek's own reserves are overlay, not chrome, and are left out.
  private func visibleBand(in vc: WorkspaceViewController) -> (
    minX: CGFloat, maxX: CGFloat, insetLeft: CGFloat
  ) {
    let peeking = hoverPeekScrollCompensation != 0
    let insets = vc.scrollView.contentInsets
    // A peek's inset is compensated in the origin; a pinned column's
    // reserve inside it is not.
    let insetLeft = insets.left - hoverPeekScrollCompensation
    let insetRight = peeking ? 0 : insets.right
    let clip = vc.scrollView.contentView.bounds
    let minX = clip.origin.x + insetLeft
    return (minX, minX + clip.width - insetLeft - insetRight, insetLeft)
  }

  /// Record where `vc`'s strip is scrolled to on its workspace, before it is
  /// left, saved, or its columns move.
  ///
  /// Left as it was while the pane map is open (its rows are scrolled to
  /// the map's ends, not the user's, and opening it recorded the real one)
  /// and before the restored window first appears (nothing is laid out yet,
  /// and the anchor is still the one read from the session).
  func noteScrollAnchor(of vc: WorkspaceViewController) {
    guard !isPaneMapOpen, pendingInitialFocus == nil, let anchor = scrollAnchor(of: vc)
    else { return }
    vc.workspace.scrollAnchor = anchor
  }

  /// Where `vc`'s strip is scrolled to now, read off its clip view and the
  /// frames its columns have. Nil before it has been laid out or with no
  /// columns.
  func scrollAnchor(of vc: WorkspaceViewController) -> ScrollAnchor? {
    guard vc.scrollView.contentView.bounds.width > 0 else { return nil }
    let band = visibleBand(in: vc)
    // A pinned column sits in the overlay, its frame not in the strip's
    // coordinates, and it is on screen wherever the strip is scrolled.
    let workspace = vc.workspace
    let strip = workspace.columns.filter { !$0.isPinned }
    let focused = workspace.columns[safe: workspace.focusedColumnIndex]
    return Self.scrollAnchor(
      columns: strip.map { ($0.id.string, $0.containerView.frame) },
      focusedIndex: strip.firstIndex { $0 === focused } ?? -1,
      bandMinX: band.minX, bandMaxX: band.maxX)
  }

  /// The anchor for a strip whose visible band runs from `bandMinX` to
  /// `bandMaxX`, or nil for a strip with no columns.
  nonisolated static func scrollAnchor(
    columns: [(id: String, frame: CGRect)], focusedIndex: Int,
    bandMinX: CGFloat, bandMaxX: CGFloat
  ) -> ScrollAnchor? {
    guard let column = columns.first(where: { $0.frame.maxX > bandMinX }) ?? columns.last
    else { return nil }
    // A pixel of slack: a column framed flush against an edge can sit a
    // rounding error past it.
    let seated =
      columns[safe: focusedIndex].map {
        $0.frame.minX >= bandMinX - 1 && $0.frame.maxX <= bandMaxX + 1
      } ?? false
    return ScrollAnchor(
      columnId: column.id, offset: Double(bandMinX - column.frame.minX), focusSeated: seated)
  }

  /// Where the visible band starts for `anchor`, now that its column lies
  /// at `columnFrame`. An offset past the column's end, left by a column
  /// that has since narrowed, is held to the column.
  nonisolated static func bandMinX(for anchor: ScrollAnchor, columnFrame: CGRect) -> CGFloat {
    columnFrame.minX + min(CGFloat(anchor.offset), columnFrame.width)
  }

  /// Lay `vc`'s strip out for the window it is about to be seen in: each
  /// column's width from its share, then the scroll from the workspace's
  /// anchor. Runs as a workspace comes into view, which is where the
  /// anchor stops being the position and the clip view's origin takes
  /// over, and before the pane map shows every workspace at once.
  ///
  /// Runs whatever has changed: a workspace out of sight keeps the widths
  /// it was left with, however the window has been resized since, so
  /// a live resize only lays out the one on screen.
  func resolveLayout(in vc: WorkspaceViewController) {
    // Nothing to measure against before the window has a width.
    guard view.bounds.width > 0 else { return }
    // `vc`'s own frame comes from the container's constraints; settle it
    // first, so a window resized while the workspace was hidden gives the
    // clip view the width the anchor is measured against.
    view.layoutSubtreeIfNeeded()
    resolveColumnWidths(in: vc)
    vc.view.layoutSubtreeIfNeeded()
    applyScrollAnchor(vc.workspace.scrollAnchor, in: vc)
  }

  /// Whether any column in `vc` has a constant other than its share
  /// resolves to now: the window, the sidebar, the gap or the display's
  /// scale has changed since it was written, or it was made before the
  /// window had a width. A column animating its width in is the
  /// animation's.
  func columnWidthsAreStale(in vc: WorkspaceViewController) -> Bool {
    vc.workspace.columns.contains { column in
      // A folded column's strip is not its share.
      guard !column.isAnimatingWidth, !column.isFolded,
        let width = resolvedWidth(column.widthFraction)
      else { return false }
      return column.widthConstraint?.constant != width
    }
  }

  /// Bring the workspace on screen in `vc` up to the width it is shown at,
  /// in one go: the anchor from where the strip is now, the widths, the
  /// layout, then the scroll back from the anchor. For callers outside a
  /// layout pass; inside one, `viewWillLayout` and `viewDidLayout` split it
  /// so the pass in progress does the laying out.
  func relayoutColumns(in vc: WorkspaceViewController) {
    guard columnWidthsAreStale(in: vc) else { return }
    let anchor = scrollAnchor(of: vc)
    resolveColumnWidths(in: vc)
    vc.view.layoutSubtreeIfNeeded()
    applyScrollAnchor(anchor, in: vc)
  }

  /// Scroll `vc`'s laid-out strip to `anchor`, and bring the focused column
  /// back inside the band if it was inside when the anchor was taken. With
  /// no anchor, or one whose column has gone, the strip starts at its
  /// leading end with the focused column brought into view.
  func applyScrollAnchor(_ anchor: ScrollAnchor?, in vc: WorkspaceViewController) {
    let workspace = vc.workspace
    let clip = vc.scrollView.contentView
    let insetLeft = visibleBand(in: vc).insetLeft
    // A pinned column is on screen wherever the strip rests.
    let focused = workspace.columns[safe: workspace.focusedColumnIndex].flatMap {
      $0.isPinned ? nil : $0
    }
    var mode: ColumnScrollMode? = .frameIn
    if let anchor,
      let column = workspace.columns.first(where: {
        $0.id.string == anchor.columnId && !$0.isPinned
      })
    {
      let bandMinX = Self.bandMinX(for: anchor, columnFrame: column.containerView.frame)
      clip.setBoundsOrigin(NSPoint(x: bandMinX - insetLeft, y: 0))
      mode = anchor.focusSeated ? .settle : nil
    } else {
      clip.setBoundsOrigin(NSPoint(x: -insetLeft, y: 0))
    }
    // Against the same band the anchor was placed in, not through
    // `computeScrollTargetX`, which measures a peek's band from the origin
    // less the compensation and would put a peek's settle a sidebar's
    // width off the anchor.
    let band = visibleBand(in: vc)
    if let mode, let focused,
      let x = Self.columnScrollTargetX(
        mode: mode,
        currentX: clip.bounds.origin.x,
        columnMinX: focused.containerView.frame.minX,
        columnWidth: focused.containerView.frame.width,
        visibleWidth: clip.bounds.width,
        contentWidth: vc.stackView.frame.width,
        insetLeft: band.insetLeft,
        insetRight: clip.bounds.width - (band.maxX - clip.bounds.origin.x),
        gap: WorkspaceViewController.outerMargin)
    {
      clip.setBoundsOrigin(NSPoint(x: x, y: 0))
    }
    vc.scrollView.reflectScrolledClipView(clip)
  }
}
