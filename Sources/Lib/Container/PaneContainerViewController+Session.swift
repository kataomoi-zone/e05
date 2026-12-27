import AppKit
import GhosttyKit
import os.log

private let logger = Logger(subsystem: LogSubsystem.app, category: "Session")

extension PaneContainerViewController {
  // MARK: - Session Save/Restore

  /// Capture the current layout as a serializable session state.
  ///
  /// `captureScrollback` reads every terminal pane's full screen and
  /// writes it to disk, which is why the autosave path leaves it off:
  /// at a 2.5s debounce the cost would land on every layout tweak. The
  /// clean-quit path turns it on, so a restart replays the history a
  /// crash would have dropped.
  public func captureSession(captureScrollback: Bool = false) -> SessionState {
    // Snapshot the live scroll position onto the current workspace so
    // it's included in the save. Other workspaces already have their
    // anchor recorded from when they were last switched away from.
    noteScrollAnchor(of: currentWorkspaceVC)

    // Drop private workspaces from the snapshot: they're explicitly
    // ephemeral and persisting their URLs would defeat the mode.
    // `focusedWorkspaceIndex` rebases onto the surviving workspaces
    // so the restore still lands on the right one — if the focused
    // workspace was itself private, focus migrates to the nearest
    // non-private predecessor (or `0` when none exists).
    let persistedWorkspaces = workspaces.enumerated().filter { !$0.element.isPrivate }
    let rebasedFocusedIndex: Int = {
      if let exact = persistedWorkspaces.firstIndex(where: { $0.offset == focusedWorkspaceIndex }) {
        return exact
      }
      let priorCount = persistedWorkspaces.filter { $0.offset < focusedWorkspaceIndex }.count
      return priorCount > 0 ? priorCount - 1 : 0
    }()

    let workspaceStates = persistedWorkspaces.compactMap { _, ws in
      captureWorkspaceState(ws, captureScrollback: captureScrollback)
    }

    // Filter the in-memory collapsed set down to ids that survived
    // the persistence filters. Private-workspace ids and pruned
    // column ids are dropped because their containers aren't on
    // disk — restoring such an id would be a dead entry.
    let persistedIds = Set(
      workspaceStates.flatMap { [$0.id] + $0.columns.map(\.id) }.compactMap { $0 })
    let collapsedIds: [String] = (sidebarVC?.collapsedItemIds() ?? [])
      .map(\.string)
      .filter(persistedIds.contains)
      .sorted()

    let session = SessionState(
      workspaces: workspaceStates,
      focusedWorkspaceIndex: rebasedFocusedIndex,
      urlBarVisible: urlBarVisible,
      sidebarPinned: sidebarVC?.wantsPinned ?? false,
      collapsedIds: collapsedIds.isEmpty ? nil : collapsedIds
    )
    // Only meaningful on a capturing pass: skipping it during autosave
    // leaves the previous quit's files alone, which is what the next
    // restore wants to find.
    if captureScrollback {
      ScrollbackStore.default.prune(keeping: session.scrollbackIDs)
    }
    return session
  }

  /// One workspace's layout as a serializable state, or `nil` when no
  /// pane in it can be persisted.
  ///
  /// Extension-internal URLs are pruned: WKWebExtension rotates the
  /// `<uuid>` in `webkit-extension://` every launch, so persisting one
  /// would point at a dead UUID on the next run and surface as an
  /// ERR_EXTENSION_NOT_FOUND ghost pane the user can't recover. Legacy
  /// session.json contents already on disk fall through to the
  /// restore-side `loadExtensionUnavailableError` path and are
  /// self-cleaning on the next save round-trip.
  func captureWorkspaceState(
    _ ws: WorkspaceModel, captureScrollback: Bool
  ) -> SessionState.WorkspaceState? {
    var columnStates: [SessionState.ColumnState] = []
    var keptColumnOriginalIndexes: [Int] = []
    for (colIdx, column) in ws.columns.enumerated() {
      var paneStates: [SessionState.PaneState] = []
      var keptPaneOriginalIndexes: [Int] = []
      for (paneIdx, pane) in column.panes.enumerated() {
        if pane.address.url.scheme == PaneAddress.extensionScheme {
          continue
        }
        var state = SessionState.PaneState(address: pane.address.description)
        if let bv = pane.browserView {
          if !pane.title.isEmpty { state.title = pane.title }
          // interactionState restores the full native back/forward
          // list + scroll/form. Read it off the live web view, or
          // carry the snapshot blob forward for a pane that hasn't
          // been refocused since restore.
          if bv.isSuspended {
            state.interactionState = bv.suspendedInteractionState
          } else {
            // `interactionState` is a synchronous round-trip to the
            // web content process; a hung process can block the main
            // thread here for the whole autosave. Time it so a stall
            // is attributable rather than a mystery freeze.
            let t0 = Date()
            state.interactionState = bv.webView.interactionState as? Data
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            if ms > 100 {
              logger.warning(
                "[session/interactionState] slow read \(ms, privacy: .public)ms for \(pane.address.url.absoluteString, privacy: .public) — a hung web content process can block the main thread here"
              )
            }
          }
        }
        // Terminal panes carry their shell's last-reported cwd so the
        // restore can relaunch the surface in the same directory.
        if let terminalView = pane.terminalView {
          if let cwd = terminalView.currentWorkingDirectory {
            state.terminalWorkingDirectory = cwd
          }
          state.terminalAgentSession = terminalView.resumableAgentSession
          // Scrollback goes to its own file, keyed by an id in the
          // pane state. Only captured when the caller asks: reading
          // the whole screen for every pane is too much work for the
          // 2.5s autosave, so it runs on quit, where losing the last
          // few seconds of history to a crash is the accepted trade.
          if captureScrollback, let text = terminalView.readScreenText(styled: true),
            let id = ScrollbackStore.default.save(text)
          {
            state.terminalScrollbackID = id
          }
        }
        paneStates.append(state)
        keptPaneOriginalIndexes.append(paneIdx)
      }
      if paneStates.isEmpty { continue }

      // Height ratios are computed against the first surviving pane
      // after the prune, not the original first pane, so the ratio
      // chain stays consistent with the column being restored.
      // Read from the column's proportions, not the frames, which a folded
      // column has hidden. An evenly divided column saves none.
      var heightRatios: [Double] = []
      let survivors = keptPaneOriginalIndexes.map { column.panes[$0] }
      let heights = survivors.compactMap { column.paneHeights[$0.id] }
      if survivors.count > 1, heights.count == survivors.count, let firstHeight = heights.first {
        heightRatios = heights.dropFirst().map { Double($0 / firstHeight) }
      }

      // Clamp focusedPaneIndex onto the survivor array. If the
      // focused pane was itself pruned, fall back to 0 — there is
      // no meaningful "next-closest" survivor to favour.
      let clampedPaneFocus =
        keptPaneOriginalIndexes.firstIndex(of: column.focusedPaneIndex) ?? 0

      columnStates.append(
        SessionState.ColumnState(
          id: column.id.string,
          panes: paneStates,
          focusedPaneIndex: clampedPaneFocus,
          heightRatios: heightRatios,
          isFolded: column.isFolded,
          isPinned: column.isPinned,
          widthFraction: column.widthFraction
        ))
      keptColumnOriginalIndexes.append(colIdx)
    }
    if columnStates.isEmpty { return nil }

    // Clamp focusedColumnIndex symmetrically with the pane-level
    // logic above.
    let clampedColFocus =
      keptColumnOriginalIndexes.firstIndex(of: ws.focusedColumnIndex) ?? 0

    return SessionState.WorkspaceState(
      id: ws.id.string,
      name: ws.name,
      columns: columnStates,
      focusedColumnIndex: clampedColFocus,
      scrollAnchor: ws.scrollAnchor
    )
  }

  /// Serial queue for the encode + atomic write half of a session
  /// save. `captureSession()` still runs on the main actor (it reads
  /// live layout and each web view's `interactionState`); only the
  /// JSON serialization and file write — which scale with the base64
  /// interactionState blobs and were previously blocking the main
  /// thread on every autosave — move here. Serial so writes land in
  /// capture order, which also lets the quit-time save barrier behind
  /// any in-flight autosave with a `.sync`.
  private static let sessionWriteQueue = DispatchQueue(
    label: "com.kawarimidoll.e05.session-write", qos: .utility)

  /// Save the current session to disk without blocking the main
  /// thread on the write. Captures on the main actor, then hands the
  /// Sendable snapshot to the write queue. This is the autosave path;
  /// the clean-quit path uses ``saveSessionAndWait()`` so the process
  /// can't exit before the final write lands.
  public func saveSession() {
    let session = captureSession()
    Self.sessionWriteQueue.async { session.save() }
  }

  /// Capture and write synchronously, blocking the caller until the
  /// file lands. Used from `applicationWillTerminate`, where a clean
  /// quit must not race the process exit. The `.sync` also barriers
  /// behind any autosave still draining on the write queue, so the
  /// final layout is what ends up on disk.
  public func saveSessionAndWait() {
    let capture = ScrollbackStore.default.capturesThisQuit(
      per: PreferencesStore.shared.preferences)
    let session = captureSession(captureScrollback: capture)
    Self.sessionWriteQueue.sync { session.save() }
  }

  /// Debounce window for autosave, matching Chromium's session-save
  /// batch delay (`kSaveDelay`, 2500ms). Layout and navigation bursts
  /// (redirect chains, SPA `pushState`, rapid pane edits) collapse
  /// into a single write once activity settles.
  private static let autosaveDebounce: TimeInterval = 2.5

  /// Schedule a debounced session save. Called from every layout /
  /// focus mutation (via `notifySidebarWorklaneDidChange`) and from
  /// browser navigation (`onURLChange`); each call supersedes the
  /// prior pending save so rapid changes coalesce into one write.
  /// This is the save path that guards against crash / force-quit
  /// data loss — `applicationWillTerminate` only fires on a clean quit.
  func scheduleSessionAutosave() {
    sessionAutosaveWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        self?.sessionAutosaveWorkItem = nil
        self?.saveSession()
      }
    }
    sessionAutosaveWorkItem = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.autosaveDebounce, execute: work)
  }

  /// Path of a pane's saved scrollback, if it recorded one. Existence is
  /// not checked here — the shell tests the file before reading it, so a
  /// path pointing at a consumed or pruned capture is already a no-op.
  private static func scrollbackPath(for state: SessionState.PaneState) -> String? {
    guard let id = state.terminalScrollbackID else { return nil }
    return ScrollbackStore.default.fileURL(id: id)?.path
  }

  /// Restore session from a saved state.
  func restoreSession(_ session: SessionState) {
    // Set first so that `setupPaneCallbacks`, run per-pane inside the
    // restore loop below, can push the right visibility state onto
    // each newly created URL bar. Applied, not only set: with no
    // workspaces saved, the seed pane is the one that stays.
    if let carried = URLBarVisibilityPreset.carriedOver(
      PreferencesStore.shared.preferences.urlBarVisibility,
      sessionPinned: session.urlBarVisible)
    {
      PreferencesStore.shared.update { $0.urlBarVisibility = carried }
    }
    applyURLBarVisibilityPreference()
    guard !session.workspaces.isEmpty else { return }

    // Tear down the seed VC installed by `viewDidLoad` — we'll replace
    // it with per-session VCs below.
    for vc in workspaceVCs {
      vc.view.removeFromSuperview()
      vc.removeFromParent()
    }
    workspaces.removeAll()
    workspaceVCs.removeAll()

    // Resolve the single pane that boots into a live `WKWebView`:
    // the focused pane of the focused workspace. Every other browser
    // pane is constructed with `startSuspended: true` and renders the
    // placeholder until first focus restores it — avoids loading
    // every restored browser pane simultaneously. When the saved
    // indices fail to resolve a target (corrupt session, every
    // workspace empty), every pane boots suspended and the first
    // user focus brings one back.
    let liveTarget: (wsIdx: Int, colIdx: Int, paneIdx: Int)? = {
      guard session.workspaces.indices.contains(session.focusedWorkspaceIndex) else {
        logger.warning(
          "[session/restore] liveTarget unresolved: focusedWorkspaceIndex out of range")
        return nil
      }
      let liveWs = session.workspaces[session.focusedWorkspaceIndex]
      guard !liveWs.columns.isEmpty else {
        logger.warning("[session/restore] liveTarget unresolved: focused workspace has no columns")
        return nil
      }
      let colIdx = min(max(liveWs.focusedColumnIndex, 0), liveWs.columns.count - 1)
      let liveCol = liveWs.columns[colIdx]
      guard !liveCol.panes.isEmpty else {
        logger.warning("[session/restore] liveTarget unresolved: focused column has no panes")
        return nil
      }
      let paneIdx = min(max(liveCol.focusedPaneIndex, 0), liveCol.panes.count - 1)
      return (session.focusedWorkspaceIndex, colIdx, paneIdx)
    }()
    for (wsIdx, wsState) in session.workspaces.enumerated() {
      let livePane = liveTarget.flatMap { $0.wsIdx == wsIdx ? ($0.colIdx, $0.paneIdx) : nil }
      buildWorkspace(from: wsState, at: workspaces.count, livePane: livePane)
    }

    // Drop workspaces that ended up empty (e.g. all addresses unparseable).
    // Invariant: no empty workspace, and at least one workspace must exist.
    // At this point the VC's view has not yet been installed into the
    // container hierarchy — the `installWorkspaceView` loop runs later.
    // The defensive `removeFromSuperview` guards against future reorders
    // that might install views before this cleanup.
    for (i, ws) in workspaces.enumerated().reversed() where ws.columns.isEmpty {
      let vc = workspaceVCs.remove(at: i)
      if vc.isViewLoaded, vc.view.superview != nil {
        vc.view.removeFromSuperview()
      }
      vc.removeFromParent()
      workspaces.remove(at: i)
    }
    if workspaces.isEmpty {
      let ws = WorkspaceModel()
      let vc = WorkspaceViewController(workspace: ws)
      addChild(vc)
      workspaces.append(ws)
      workspaceVCs.append(vc)
    }

    focusedWorkspaceIndex = min(max(session.focusedWorkspaceIndex, 0), workspaces.count - 1)
    // Install every workspace's view upfront but keep them all visible
    // for now. If we hid non-current VCs here, AppKit would notice the
    // current first responder (set by the per-column `setFocus` calls
    // above) is in a newly-hidden view and reshuffle to the leftmost
    // visible pane — whose `onFocusChanged` callback then overwrites
    // `ws.focusedColumnIndex` to 0. Deferring the hide until after
    // `restoreFocusInCurrentWorkspace` commits the target first
    // responder side-steps that cascade.
    for (i, vc) in workspaceVCs.enumerated() {
      installWorkspaceView(vc, makeCurrent: i == focusedWorkspaceIndex)
      vc.view.isHidden = false
    }
    view.layoutSubtreeIfNeeded()
    // `setFocus` during the addColumn loop above leaves stale focus
    // borders on whichever column was last-inserted in each workspace
    // — its own clear-previous logic only tracks the single most-recent
    // pane, not the cross-workspace / cross-column trail. Wipe every
    // pane now so the final `restoreFocus` puts a single clean border
    // on the saved current pane.
    for ws in workspaces {
      clearAllFocusBorders(in: ws)
    }
    // Snapshot the intended focus target BEFORE running restoreFocus.
    // The initial responder cascade (when the window later becomes key)
    // would otherwise overwrite `ws.focusedColumnIndex` to 0, and any
    // re-apply in viewDidAppear would read that clobbered value.
    let ws = currentWorkspace
    if !ws.columns.isEmpty {
      let colIdx = min(max(ws.focusedColumnIndex, 0), ws.columns.count - 1)
      let column = ws.columns[colIdx]
      let paneIdx = min(max(column.focusedPaneIndex, 0), column.panes.count - 1)
      pendingInitialFocus = (focusedWorkspaceIndex, colIdx, paneIdx)
      logger.debug(
        "restoreSession snapshot focus ws=\(self.focusedWorkspaceIndex) col=\(colIdx) pane=\(paneIdx)"
      )
    }
    restoreFocusInCurrentWorkspace()
    // First responder now firmly on current WS's target pane — safe to
    // hide the non-current VCs without triggering an AppKit reshuffle.
    for (i, vc) in workspaceVCs.enumerated() where i != focusedWorkspaceIndex {
      vc.view.isHidden = true
    }
  }

  /// Rebuild the workspace `wsState` describes and insert it at `index`,
  /// which becomes the focused workspace so column creation routes
  /// through its VC. The VC's view is left out of the hierarchy for the
  /// caller to install. Only the pane at `livePane` (column, pane) boots
  /// a live web view; every other one starts suspended, so a restore
  /// doesn't load every page at once.
  @discardableResult
  func buildWorkspace(
    from wsState: SessionState.WorkspaceState, at index: Int, livePane: (Int, Int)?
  ) -> WorkspaceModel {
    // Carry the saved ULID through so the sidebar's `collapsedIds`
    // set keeps matching the restored workspace; missing ids
    // (older session.json) fall back to a fresh ULID, which
    // drops any persisted collapse entry that referenced the
    // gone identity.
    let wsId = wsState.id.map(ULID.init) ?? ULID()
    let ws = WorkspaceModel(id: wsId)
    ws.name = wsState.name
    ws.scrollAnchor = wsState.scrollAnchor
    let vc = WorkspaceViewController(workspace: ws)
    addChild(vc)
    workspaces.insert(ws, at: index)
    workspaceVCs.insert(vc, at: index)
    focusedWorkspaceIndex = index

    for (colIdx, colState) in wsState.columns.enumerated() {
      let paneStates = colState.panes.map(Self.restoredPaneState)
      guard let firstPaneState = paneStates.first else { continue }
      let firstAddress = PaneAddress(firstPaneState.address) ?? .terminal

      let firstIsLive = livePane.map { $0 == (colIdx, 0) } ?? false
      let columnId = colState.id.map(ULID.init) ?? ULID()
      let column = addColumn(
        address: firstAddress,
        dependencies: PaneDependencies(
          startSuspended: !firstIsLive,
          initialTitle: firstPaneState.title,
          initialInteractionState: firstPaneState.interactionState,
          terminalWorkingDirectory: firstPaneState.terminalWorkingDirectory,
          terminalScrollbackPath: Self.scrollbackPath(for: firstPaneState),
          terminalAgentSession: firstPaneState.terminalAgentSession
        ),
        focusOnInsert: false,
        animated: false,
        id: columnId
      )
      // A column saved before widths were shares has none, and opens at
      // half the window. The constant follows when the workspace is shown.
      column.widthFraction = colState.widthFraction ?? .half
      // Direct assignment rather than `handleTitleChange`: restore
      // runs before the sidebar view is installed, and we don't
      // want the header overlay flash / window.title write /
      // debounce timer that the shared handler triggers.
      if let title = firstPaneState.title {
        column.panes.first?.title = title
      }

      for (offset, paneState) in paneStates.dropFirst().enumerated() {
        let paneIdx = offset + 1
        let address = PaneAddress(paneState.address) ?? .terminal
        let isLive = livePane.map { $0 == (colIdx, paneIdx) } ?? false
        let pane = makePane(
          address: address,
          dependencies: PaneDependencies(
            startSuspended: !isLive,
            initialTitle: paneState.title,
            initialInteractionState: paneState.interactionState,
            terminalWorkingDirectory: paneState.terminalWorkingDirectory,
            terminalScrollbackPath: Self.scrollbackPath(for: paneState),
            terminalAgentSession: paneState.terminalAgentSession
          )
        )
        if let title = paneState.title { pane.title = title }
        setupPaneCallbacks(pane: pane)
        column.panes.append(pane)
        // As `insertColumn` does for a column's first pane. Extensions
        // loading at launch pick these up from their startup seed, but
        // a workspace reopened later has nothing else to tell them.
        ExtensionController.shared.notifyTabOpened(pane)
      }

      if column.panes.count > 1 {
        rebuildColumnView(column: column)

        let expectedRatios = column.panes.count - 1
        if colState.heightRatios.count == expectedRatios {
          setPaneHeights([1] + colState.heightRatios.map { CGFloat($0) }, in: column)
        }
      }

      if (0..<column.panes.count).contains(colState.focusedPaneIndex) {
        column.focusedPaneIndex = colState.focusedPaneIndex
      }

      // Apply persisted fold state after every pane is in place so
      // the folded-label text can read the right pane count and
      // title. Focus border placement on the folded label is
      // handled by the normal restore-focus path that runs later
      // (already keyed off `column.isFolded`).
      if colState.isFolded {
        applyRestoredFoldState(to: column)
      }
      // Lift a persisted-pinned column into the leading overlay. The
      // VC isn't in the window hierarchy yet, but reparenting and the
      // inset write don't need it; `installWorkspaceView` re-applies
      // the composed inset when it seats the view. Enforce one pin per
      // workspace here too — a hand-edited / corrupt session with two
      // pinned columns would otherwise stack both at the same leading
      // x with only the first's width reserved.
      if colState.isPinned, pinnedColumn(in: vc) == nil {
        applyPin(column, in: vc)
      }
    }

    preserveSurfaces(in: ws)
    if !ws.columns.isEmpty {
      ws.focusedColumnIndex = min(max(wsState.focusedColumnIndex, 0), ws.columns.count - 1)
    }
    logger.debug(
      "buildWorkspace wsId=\(String(describing: ws.id), privacy: .public) saved focusedCol=\(wsState.focusedColumnIndex) → set to \(ws.focusedColumnIndex), columns=\(ws.columns.count)"
    )
    return ws
  }
}

extension PaneContainerViewController {
  /// Apply a report from an agent's lifecycle hook (`e05 agent-hook`),
  /// relayed over the control socket. Returns an error message for the
  /// CLI, or nil when the report landed.
  ///
  /// Saves soon after, like a `cd`: the report is what lets a crash or a
  /// force quit still reopen the conversation, not only a clean quit.
  public func recordAgentSession(
    agent: String, event: String, sessionID: String, paneID: String, pid: Int
  ) -> String? {
    guard let event = TerminalAgentTracker.Event(rawValue: event) else {
      return "unknown event: \(event)"
    }
    guard let session = TerminalAgentSession(agent: agent, sessionID: sessionID) else {
      return "unsupported agent or session id"
    }
    guard pid > 1, let pid = pid_t(exactly: pid) else { return "invalid pid" }
    guard let terminal = terminal(agentHookPaneID: paneID) else {
      return "no pane with id \(paneID)"
    }
    terminal.recordAgentSession(event, session: session, pid: pid)
    scheduleSessionAutosave()
    return nil
  }

  /// Apply a shell's report of the agent-starting line it is about to run
  /// (`e05 agent-command`). Returns an error message for the CLI, or nil
  /// when the report landed.
  public func recordAgentCommand(line: String, paneID: String, key: String) -> String? {
    guard let terminal = terminal(agentHookPaneID: paneID) else {
      return "no pane with id \(paneID)"
    }
    return terminal.noteAgentCommandLine(line, key: key) ? nil : "not the key of the pane's shell"
  }

  /// Looks through the undo-close stash too: a closed pane's agent keeps
  /// running for the undo window, and a report missed there would come
  /// back stale.
  private func terminal(agentHookPaneID paneID: String) -> GhosttyTerminalView? {
    let panes = workspaces.flatMap(\.columns).flatMap(\.panes) + recentlyClosed.map(\.pane)
    return panes.lazy
      .compactMap(\.terminalView)
      .first { $0.agentHookPaneID == paneID }
  }

  /// The state a saved pane reopens from. A start page, which panes no
  /// longer have, reopens as a fresh blank page: its URL bar offers what
  /// the start page did. Nothing else saved with it carries over — a
  /// title or a page history would put the blank page back under the
  /// start page's name and address.
  static func restoredPaneState(_ saved: SessionState.PaneState) -> SessionState.PaneState {
    let url = PaneAddress(saved.address)?.url
    guard url?.scheme == PaneAddress.internalScheme, url?.host() == "start" else { return saved }
    return SessionState.PaneState(address: PaneAddress.blankBrowser.description)
  }
}
