import AppKit

/// The history, bookmarks and downloads pages: opening one, and what
/// its rows do.
extension PaneContainerViewController {
  /// Focus the open `page`, or open it as a new column in the focused
  /// workspace when none is open. A private workspace takes it like any
  /// other: the page lists the stores, which a private workspace does
  /// not write to, and what it opens lands in that workspace.
  func openListPage(_ page: PaneAddress.ListPage) {
    let kind = PaneAddress.list(page).kind
    let open = Self.firstPane(
      in: workspaces.map { $0.columns.flatMap(\.panes) },
      startingAt: focusedWorkspaceIndex
    ) { $0.address.kind == kind }
    if let open {
      focusPane(id: open.id)
    } else {
      addColumn(address: .list(page))
    }
    showToast(page.title)
  }

  /// The first pane matching `isMatch`, looking through the workspace
  /// at `start` before the others, in order.
  nonisolated static func firstPane<Pane>(
    in workspaces: [[Pane]], startingAt start: Int, where isMatch: (Pane) -> Bool
  ) -> Pane? {
    let rest = workspaces.indices.filter { $0 != start }
    let order = workspaces.indices.contains(start) ? [start] + rest : rest
    for index in order {
      if let pane = workspaces[index].first(where: isMatch) { return pane }
    }
    return nil
  }

  /// A row opens its page as a new column beside the list, and a
  /// Cmd-click in a new workspace of its own.
  func wireListPage(_ lv: ListPaneView, of pane: PaneModel) {
    lv.onFocusChanged = { [weak self, weak pane] in
      guard let self, let pane else { return }
      self.handleFocusChange(from: pane)
    }
    handleTitleChange(pane: pane, title: lv.page.title)
    let open: (String) -> Void = { [weak self] urlString in
      guard let url = URL(string: urlString) else { return }
      self?.addColumn(address: PaneAddress(url))
    }
    let openInNewWorkspace: (String) -> Void = { [weak self] urlString in
      guard let url = URL(string: urlString) else { return }
      self?.createWorkspace(initialAddress: PaneAddress(url))
    }
    lv.historyList?.onOpen = open
    lv.historyList?.onOpenInNewWorkspace = openInNewWorkspace
    lv.bookmarksList?.onOpen = open
    lv.bookmarksList?.onOpenInNewWorkspace = openInNewWorkspace
    if let downloads = lv.downloadsList { wireDownloadsList(downloads) }
  }

  /// The downloads panel in the bottom-trailing corner, above the panes
  /// and the sidebar, with the downloads page's row actions.
  func installDownloadsPanel() {
    let panel = DownloadsPanelView(manager: downloadsManager)
    view.addSubview(panel)
    NSLayoutConstraint.activate([
      panel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      panel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
    ])
    wireDownloadsList(panel.list)
  }

  private func wireDownloadsList(_ list: DownloadsListView) {
    list.onCancel = { [weak self] id in self?.downloadsManager.cancel(id: id) }
    list.onPause = { [weak self] id in self?.downloadsManager.pause(id: id) }
    list.onResume = { [weak self] id in self?.downloadsManager.resume(id: id) }
    list.onRemove = { [weak self] id in self?.downloadsManager.remove(id: id) }
    list.onShowInFinder = { [weak self] path in
      // Empty `destination` means the download never reached the
      // `decideDestinationUsing` step (e.g. failed mid-negotiation)
      // — bailing avoids opening a pane on an invalid file URL.
      guard let self, !path.isEmpty else { return }
      // A file moved or deleted since says so rather than opening a
      // folder with nothing selected, or a pane on a folder that is
      // gone.
      guard FileManager.default.fileExists(atPath: path) else {
        self.showToast("No such path: \(path)", style: .error)
        return
      }
      let file = URL(fileURLWithPath: path)
      let folder = file.deletingLastPathComponent().path(percentEncoded: false)
      let column = self.addColumn(address: .finder(path: folder))
      column.panes.first?.finderView?.reloadItemsAndSelect(at: [file])
    }
    list.onCopyURL = { [weak self] id in
      // Re-read through the manager rather than caching the URL in
      // the cell: if the row has been rewritten between menu render
      // and click, the live value is still the one copied.
      guard let entry = self?.downloadsManager.all().first(where: { $0.id == id })
      else { return }
      let pb = NSPasteboard.general
      pb.clearContents()
      pb.setString(entry.url, forType: .string)
    }
  }
}
