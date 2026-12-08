import AppKit
import UniformTypeIdentifiers
import WebKit
import os.log

private let logger = Logger(subsystem: LogSubsystem.app, category: "DownloadsManager")

/// Lifecycle state of a single download. Stored as raw Int in the DB.
/// New cases must use fresh rawValues — existing rows carry historical
/// numbers and must continue to decode to the same state.
public enum DownloadState: Int {
  case downloading = 0
  case completed = 1
  case failed = 2
  case cancelled = 3
  case paused = 4
}

/// In-memory representation of a single download. The `wkDownload` is
/// `nil` for entries loaded from DB after app relaunch (WKDownload
/// objects don't survive restart), so those entries can be deleted but
/// not cancelled.
@MainActor
public final class Download {
  public let id: Int64
  public let url: String
  public var filename: String
  public var destination: String
  public var state: DownloadState
  public var bytesWritten: Int64
  public var totalBytes: Int64
  public let startedAt: Date
  public var completedAt: Date?
  public var errorMessage: String?
  /// True for a download started from a private workspace. Such entries
  /// live only in memory — they never touch the SQLite `DownloadsStore`
  /// — so they disappear when the app quits, matching how Safari /
  /// Firefox / Brave drop private-session downloads.
  public let isPrivate: Bool
  /// WebKit resume blob for a *paused private* download, held in memory
  /// instead of the on-disk `resume/<id>.resume` sidecar that public
  /// downloads use — a private download must leave no trace on disk, and
  /// the sidecar would otherwise outlive the (un-persisted) entry as an
  /// orphan after a relaunch. nil for public downloads (they keep using
  /// the sidecar) and for any download that isn't paused.
  public var privateResumeData: Data?
  /// Live handle used to cancel an active download. Released once the
  /// download terminates (completed / failed / cancelled).
  public weak var wkDownload: WKDownload?

  init(
    id: Int64, url: String, filename: String, destination: String,
    state: DownloadState, bytesWritten: Int64, totalBytes: Int64,
    startedAt: Date, completedAt: Date? = nil, errorMessage: String? = nil,
    isPrivate: Bool = false, wkDownload: WKDownload? = nil
  ) {
    self.id = id
    self.url = url
    self.filename = filename
    self.destination = destination
    self.state = state
    self.bytesWritten = bytesWritten
    self.totalBytes = totalBytes
    self.startedAt = startedAt
    self.completedAt = completedAt
    self.errorMessage = errorMessage
    self.isPrivate = isPrivate
    self.wkDownload = wkDownload
  }
}

/// Opaque handle returned by `DownloadsManager.addListener(_:)`. Pass
/// it back to `removeListener(_:)` to unregister a callback.
public final class DownloadsListenerToken {
  fileprivate let id = UUID()
  fileprivate init() {}
}

/// Coordinates active `WKDownload` sessions with the persistent
/// `DownloadsStore`. Fires registered listeners after every mutation so
/// observers (the downloads page, a future status bar) can
/// refresh without polling. Listeners are multiplexed via
/// `addListener`/`removeListener` — there is no single-slot property.
@MainActor
public final class DownloadsManager: NSObject, WKDownloadDelegate {
  /// Process-wide singleton. `PaneContainerViewController` wires the
  /// host-window provider on init; Settings reaches this directly
  /// for the Reset "Clear Downloads list" action so the in-memory
  /// downloads array and the SQLite store stay in lock-step. Tests
  /// construct local instances against an in-memory store.
  public static let shared = DownloadsManager(store: DownloadsStore.shared)

  private let store: DownloadsStore
  private var downloads: [Download] = []
  /// Maps live WKDownload to its DB id so delegate callbacks can
  /// locate the corresponding record without scanning `downloads`.
  private var activeByWKDownload: [ObjectIdentifier: Int64] = [:]
  /// Next synthetic id for a private (in-memory only) download.
  /// Decrements from -1 so private ids never collide with the positive
  /// SQLite rowids real downloads carry. The negative id is the whole
  /// trick: every downstream `store.update*(id:)` matches no row and
  /// no-ops, so the private download is tracked in `downloads` and the
  /// UI without ever being persisted — no per-call-site guarding needed.
  private var nextEphemeralDownloadId: Int64 = -1
  /// KVO observations per active download, keyed by id.
  private var progressObservations: [Int64: NSKeyValueObservation] = [:]
  /// Registered mutation observers, keyed by token id. Insertion order
  /// isn't guaranteed on dispatch since listeners should be independent.
  private var listeners: [UUID: () -> Void] = [:]

  /// Whether a throttled progress-driven `fireListeners` is already
  /// pending — set by ``scheduleProgressListenerFire()``.
  private var progressFireScheduled = false

  /// Resolves the host `NSWindow` the destination prompt sheet should
  /// attach to. Single-window invariant guarantees one valid target
  /// when the prompt fires; the closure is queried lazily because the
  /// window isn't attached at `init` time. nil-result causes the
  /// manager to fall back to a deterministic `~/Downloads` path so
  /// tests and headless launch paths still complete.
  public var windowProvider: (@MainActor () -> NSWindow?)?

  /// FIFO of pending destination prompts. `WKWebView` can issue
  /// `decideDestinationUsing` for several downloads concurrently
  /// (Cmd-clicking a list of links, a page that triggers multiple
  /// blob downloads, etc.), but `NSWindow.beginSheet` accepts a
  /// single sheet at a time. Serialise here so each user choice is
  /// resolved against a fresh sheet.
  private var pendingDestinationPrompts: [DestinationPromptRequest] = []
  /// The prompt on screen and its panel, so a download that fails
  /// while the user is still choosing can take its sheet down.
  private var presentedDestinationPrompt: (request: DestinationPromptRequest, panel: NSSavePanel)?

  /// Headless WKWebView used solely as the entry point for
  /// `resumeDownload(fromResumeData:)`. It's never attached to a
  /// view hierarchy — the API just requires a WKWebView instance to
  /// kick off the resumed transfer. Using a shared dedicated one
  /// keeps resume independent of whatever BrowserPaneView the
  /// original download came from (that pane may have been closed).
  ///
  /// Configuration inherits `WKWebsiteDataStore.default()` (the
  /// persistent store) so resumed transfers carry the same
  /// cookies / auth tokens the originating pane used. If
  /// BrowserPaneView ever switches to non-persistent or per-profile
  /// data stores, this needs to be revisited — otherwise auth-
  /// gated downloads would 401 after pause.
  private let resumeWebView: WKWebView = {
    let config = WKWebViewConfiguration()
    return WKWebView(frame: .zero, configuration: config)
  }()

  /// Register a mutation observer. Listeners re-read via `all()`.
  /// Returns a token; pass it to `removeListener(_:)`
  /// to unregister. Listeners are invoked synchronously on the main
  /// actor right after each mutation.
  @discardableResult
  public func addListener(_ block: @escaping () -> Void) -> DownloadsListenerToken {
    let token = DownloadsListenerToken()
    listeners[token.id] = block
    return token
  }

  /// Unregister a previously added listener. No-op if the token is
  /// unknown (already removed or from a different manager).
  public func removeListener(_ token: DownloadsListenerToken) {
    listeners.removeValue(forKey: token.id)
  }

  private func fireListeners() {
    // Snapshot the values before iterating. A listener that
    // registers or unregisters from within its callback would
    // otherwise mutate the dictionary mid-iteration, which Swift's
    // Dictionary traps on. The snapshot cost is negligible for
    // the listener counts we expect (≤ single digits).
    for block in Array(listeners.values) { block() }
  }

  /// Rate-limit progress-driven listener fan-out to ~10Hz.
  /// `fractionCompleted` KVO fires per byte-chunk, so a fast download —
  /// or several at once — would otherwise flood the main actor with
  /// fan-outs that each reload the downloads page. The entry model
  /// is updated immediately by the caller; only this UI fan-out is
  /// coalesced. Completion and failure fire `fireListeners()` directly,
  /// so the terminal state is never delayed by the throttle.
  private func scheduleProgressListenerFire() {
    guard !progressFireScheduled else { return }
    progressFireScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      guard let self else { return }
      self.progressFireScheduled = false
      self.fireListeners()
    }
  }

  public init(store: DownloadsStore) {
    self.store = store
    super.init()
    loadFromDB()
  }

  // MARK: - Sidecar paths

  /// Directory holding resume-data sidecar files, one per paused
  /// download. `~/Library/Application Support/<bundle-id>/resume/<id>.resume`
  /// (resolved through `E05Paths.default.dataDir`). Lives under
  /// `Application Support` rather than `Caches` because resume data
  /// is the only way to continue an interrupted download — losing it
  /// forces the user to re-fetch from byte zero, which is state-like
  /// rather than regenerable cache.
  private static var resumeDir: URL {
    E05Paths.default.dataDir.appendingPathComponent(
      "resume", isDirectory: true)
  }

  /// Sidecar URL for a given download id. Located under
  /// `Application Support/<bundle-id>/resume/` rather than `Caches`
  /// because losing it forces the user to re-fetch the download
  /// from byte zero, which is state-like rather than regenerable
  /// cache. Exposed so tests can verify the path format without
  /// running a real download.
  public static func sidecarURL(for id: Int64) -> URL {
    resumeDir.appendingPathComponent("\(id).resume")
  }

  private static func ensureResumeDir() {
    try? FileManager.default.createDirectory(
      at: resumeDir, withIntermediateDirectories: true
    )
  }

  // MARK: - Startup

  /// Load persisted rows from the DB and mark any leftover
  /// `.downloading` entries as cancelled (their WKDownload is gone).
  private func loadFromDB() {
    downloads = store.all().map { entry in
      Download(
        id: entry.id, url: entry.url, filename: entry.filename,
        destination: entry.destination,
        state: DownloadState(rawValue: entry.state) ?? .failed,
        bytesWritten: entry.bytesWritten, totalBytes: entry.totalBytes,
        startedAt: entry.startedAt, completedAt: entry.completedAt,
        errorMessage: entry.errorMessage, wkDownload: nil
      )
    }
    var demotedActive = 0
    for d in downloads where d.state == .downloading {
      d.state = .cancelled
      d.errorMessage = "App was closed during download"
      d.completedAt = Date()
      store.updateState(
        id: d.id, state: d.state.rawValue,
        completedAt: d.completedAt, errorMessage: d.errorMessage
      )
      demotedActive += 1
    }
    // Paused entries need their sidecar to resume. If it was
    // deleted out-of-band (manual rm, disk wipe, etc.) demote
    // the row to failed so the UI reflects reality.
    var demotedPaused = 0
    for d in downloads where d.state == .paused {
      if !FileManager.default.fileExists(atPath: Self.sidecarURL(for: d.id).path) {
        d.state = .failed
        d.errorMessage = "Resume data missing"
        d.completedAt = Date()
        store.updateState(
          id: d.id, state: d.state.rawValue,
          completedAt: d.completedAt, errorMessage: d.errorMessage
        )
        demotedPaused += 1
      }
    }
    if demotedActive > 0 || demotedPaused > 0 {
      logger.info(
        "loadFromDB demoted entries: \(demotedActive) downloading→cancelled, \(demotedPaused) paused→failed"
      )
    }
  }

  /// Snapshot of the current download list, ordered newest first.
  public func all() -> [Download] { downloads }

  // MARK: - Intake

  /// Adopt a `WKDownload` that just emerged from a navigation
  /// response. Inserts a placeholder record immediately so the UI
  /// can show the new row before `decideDestinationUsing` fires.
  public func adopt(_ wkDownload: WKDownload, isPrivate: Bool = false) {
    wkDownload.delegate = self
    let url = wkDownload.originalRequest?.url?.absoluteString ?? ""
    logger.info(
      "[downloads] adopt url=\(url, privacy: .public) isPrivate=\(isPrivate ? "yes" : "no", privacy: .public)"
    )
    let id: Int64
    if isPrivate {
      // A private-workspace download is never written to the store, so
      // its URL / filename / destination leave no trace once the app
      // quits. The synthetic negative id keeps it out of the DB-rowid
      // namespace; every later `store.update*(id:)` then targets a
      // non-existent row and silently no-ops.
      id = nextEphemeralDownloadId
      nextEphemeralDownloadId -= 1
    } else {
      id = store.insert(
        url: url, filename: "", destination: "",
        state: DownloadState.downloading.rawValue
      )
      guard id >= 0 else {
        logger.error("Failed to insert download record for URL \(url, privacy: .public)")
        return
      }
    }
    let entry = Download(
      id: id, url: url, filename: "", destination: "",
      state: .downloading, bytesWritten: 0, totalBytes: 0,
      startedAt: Date(), isPrivate: isPrivate, wkDownload: wkDownload
    )
    downloads.insert(entry, at: 0)
    activeByWKDownload[ObjectIdentifier(wkDownload)] = id
    fireListeners()
  }

  // MARK: - WKDownloadDelegate

  public func download(
    _ download: WKDownload,
    decideDestinationUsing response: URLResponse,
    suggestedFilename: String
  ) async -> URL? {
    guard let id = activeByWKDownload[ObjectIdentifier(download)],
      let entry = downloads.first(where: { $0.id == id })
    else {
      return nil
    }

    // Resumed downloads keep their original destination so WebKit
    // appends partial bytes to the existing file. Skip dedup and
    // totalBytes overwrite — the 206 Partial Content response
    // reports only the remaining chunk, not the full file size.
    if !entry.destination.isEmpty {
      let url = URL(fileURLWithPath: entry.destination)
      let observation = download.progress.observe(
        \.fractionCompleted, options: [.new]
      ) { [weak self, weak entry] progress, _ in
        Task { @MainActor in
          guard let self, let entry else { return }
          entry.bytesWritten = Int64(progress.completedUnitCount)
          if entry.totalBytes == 0 {
            entry.totalBytes = Int64(progress.totalUnitCount)
          }
          self.scheduleProgressListenerFire()
        }
      }
      progressObservations[id] = observation
      return url
    }

    let sanitized = Self.sanitize(filename: suggestedFilename)
    let destinationURL: URL
    let preferences = PreferencesStore.shared.preferences
    if preferences.alwaysPromptDownload, let window = windowProvider?() {
      guard
        let chosen = await presentDestinationPrompt(
          downloadId: id, suggested: sanitized, window: window
        )
      else {
        // User dismissed the sheet. Returning nil cancels the
        // download — WebKit fires `didFailWithError` with
        // `NSURLErrorCancelled`, which the existing failure
        // branch flips to `.cancelled` for the row.
        return nil
      }
      // The download may have been removed or cleared while the panel
      // was up, and replacing a file for it would lose the file.
      guard activeByWKDownload[ObjectIdentifier(download)] == id else { return nil }
      // WebKit fails a download whose destination already exists, and
      // the panel has asked the user to confirm replacing it. To the
      // Trash rather than gone: the download may yet fail, and leave
      // nothing in the file's place.
      if FileManager.default.fileExists(atPath: chosen.path) {
        do {
          try FileManager.default.trashItem(at: chosen, resultingItemURL: nil)
        } catch {
          logger.warning(
            "[downloads/prompt] failed to replace existing file: \(error.localizedDescription, privacy: .public)"
          )
        }
      }
      destinationURL = chosen
    } else {
      // `alwaysPromptDownload == false` or headless / pre-window:
      // both paths route through the dedup helper, which lands a
      // collision-free file inside the configured default directory
      // (or `~/Downloads` when the preference is unset).
      //
      // Why headless cannot just cancel: WKDownload is already in
      // flight by the time `adopt` and this delegate fire, so
      // refusing to pick a destination would leave the row stuck
      // in `.downloading` until the failure timeout. The headless
      // case only fires under tests or an early-launch race before
      // the container's view attaches to the window.
      if windowProvider?() == nil {
        logger.warning(
          "[downloads/prompt] window unavailable; falling back to default download directory"
        )
      }
      destinationURL = Self.destinationURL(for: sanitized)
    }
    // Surface the final on-disk name so what the user sees in the
    // downloads page matches the file it reveals.
    let filename = destinationURL.lastPathComponent
    entry.filename = filename
    entry.destination = destinationURL.path
    if response.expectedContentLength > 0 {
      entry.totalBytes = response.expectedContentLength
    }
    store.updateFilename(id: id, filename: filename, destination: destinationURL.path)
    store.updateProgress(
      id: id, bytesWritten: entry.bytesWritten, totalBytes: entry.totalBytes
    )

    // KVO on NSProgress. `fractionCompleted` fires on every byte
    // chunk during active transfer — keep the closure cheap.
    //
    // Fresh downloads let KVO overwrite totalBytes on every tick;
    // NSProgress may update totalUnitCount as the transfer
    // progresses (chunked responses, redirects resolving size),
    // and the latest value is always authoritative. The resumed
    // branch above intentionally guards this because 206 Partial
    // Content reports only the remaining chunk, not the full
    // file, which would otherwise shrink our totalBytes mid-run.
    let observation = download.progress.observe(
      \.fractionCompleted, options: [.new]
    ) { [weak self, weak entry] progress, _ in
      Task { @MainActor in
        guard let self, let entry else { return }
        entry.bytesWritten = Int64(progress.completedUnitCount)
        entry.totalBytes = Int64(progress.totalUnitCount)
        self.scheduleProgressListenerFire()
      }
    }
    progressObservations[id] = observation

    fireListeners()
    return destinationURL
  }

  public func downloadDidFinish(_ download: WKDownload) {
    guard let id = activeByWKDownload.removeValue(forKey: ObjectIdentifier(download)),
      let entry = downloads.first(where: { $0.id == id })
    else { return }
    entry.state = .completed
    entry.completedAt = Date()
    entry.wkDownload = nil
    progressObservations.removeValue(forKey: id)?.invalidate()

    // Finalize byte counts. Small files often complete before
    // `fractionCompleted` KVO has a chance to fire (totalUnitCount
    // stays 0 when Content-Length is missing or the transfer is
    // instant), so pulling the progress directly here catches what
    // the observer missed. The destination file stat is a last
    // resort for the "totalUnitCount = 0" case.
    entry.bytesWritten = max(entry.bytesWritten, Int64(download.progress.completedUnitCount))
    entry.totalBytes = max(entry.totalBytes, Int64(download.progress.totalUnitCount))
    if entry.bytesWritten == 0,
      let size = try? FileManager.default.attributesOfItem(atPath: entry.destination)[.size]
        as? Int64
    {
      entry.bytesWritten = size
      if entry.totalBytes == 0 {
        entry.totalBytes = size
      }
    }

    store.updateProgress(
      id: id, bytesWritten: entry.bytesWritten, totalBytes: entry.totalBytes
    )
    store.updateState(
      id: id, state: entry.state.rawValue,
      completedAt: entry.completedAt, errorMessage: nil
    )
    fireListeners()
  }

  public func download(
    _ download: WKDownload,
    didFailWithError error: Error,
    resumeData _: Data?
  ) {
    // Intentionally ignore the delegate-supplied resumeData.
    // WebKit also emits resume blobs for transient transport
    // failures (TLS reset, Wi-Fi drop, etc.), but e05 treats
    // "pause" as a user-initiated action only — surfacing a
    // failed download as "paused" without the user asking for
    // it would be confusing. Revisit if auto-recovery lands.
    guard let id = activeByWKDownload.removeValue(forKey: ObjectIdentifier(download)),
      let entry = downloads.first(where: { $0.id == id })
    else { return }
    // User-initiated cancel surfaces as NSURLErrorCancelled.
    let isCancelled = (error as NSError).code == NSURLErrorCancelled
    entry.state = isCancelled ? .cancelled : .failed
    entry.completedAt = Date()
    entry.errorMessage = error.localizedDescription
    entry.wkDownload = nil
    progressObservations.removeValue(forKey: id)?.invalidate()
    store.updateState(
      id: id, state: entry.state.rawValue,
      completedAt: entry.completedAt, errorMessage: entry.errorMessage
    )
    withdrawDestinationPrompt(downloadId: id)
    fireListeners()
  }

  // MARK: - User actions

  /// Cancel an in-flight transfer.
  ///
  /// - `.downloading`: delegates to WebKit, which fires
  ///   `didFailWithError` with `NSURLErrorCancelled` and flips the
  ///   entry to `.cancelled`.
  /// - `.paused`: paused entries have no live `WKDownload` (pause
  ///   nils it out after writing the sidecar), so WebKit can't do
  ///   the transition for us. Mirror `pause`'s own cancellation
  ///   branch: drop the sidecar and push the entry to `.cancelled`
  ///   directly. The row then sits in a terminal state where the UI
  ///   shows remove (×) instead of cancel, matching the invariant
  ///   "you can't drop a live transfer without first cancelling it".
  /// - Terminal states (`completed` / `failed` / `cancelled`): no-op;
  ///   `remove(id:)` is the appropriate next action.
  public func cancel(id: Int64) {
    guard let entry = downloads.first(where: { $0.id == id }) else { return }
    switch entry.state {
    case .downloading:
      guard let wk = entry.wkDownload else { return }
      wk.cancel(nil)
    case .paused:
      try? FileManager.default.removeItem(at: Self.sidecarURL(for: id))
      entry.state = .cancelled
      entry.completedAt = Date()
      store.updateState(
        id: id, state: entry.state.rawValue,
        completedAt: entry.completedAt, errorMessage: nil
      )
      fireListeners()
    case .completed, .failed, .cancelled:
      break
    }
  }

  /// Pause an active download. Saves a sidecar file with the WebKit
  /// resume data so `resume(id:)` can pick up where we left off.
  ///
  /// If the server doesn't advertise Range support, WebKit returns
  /// nil resume data from `cancel()`. We surface that as a plain
  /// cancellation with an explanatory errorMessage so the user
  /// understands why Pause wasn't honored, instead of silently
  /// falling back to "restart from zero on resume".
  public func pause(id: Int64) {
    guard let entry = downloads.first(where: { $0.id == id }),
      entry.state == .downloading,
      let wk = entry.wkDownload
    else { return }

    // Detach from live tracking BEFORE cancel so the
    // didFailWithError callback that WebKit fires as a side
    // effect of cancellation no-ops (its guard on
    // activeByWKDownload will miss).
    activeByWKDownload.removeValue(forKey: ObjectIdentifier(wk))
    progressObservations.removeValue(forKey: id)?.invalidate()
    entry.wkDownload = nil

    Task { @MainActor in
      let resumeData = await wk.cancel()
      if let data = resumeData {
        if entry.isPrivate {
          // Private downloads keep their resume blob in memory — writing
          // the sidecar would leave partial bytes on disk that outlive
          // the un-persisted entry as an orphan (no DB row reclaims it
          // on relaunch). The store update is a no-op for the negative
          // id anyway, so it's skipped.
          entry.privateResumeData = data
          entry.state = .paused
        } else {
          Self.ensureResumeDir()
          do {
            try data.write(to: Self.sidecarURL(for: id), options: .atomic)
            entry.state = .paused
            store.updateState(
              id: id, state: entry.state.rawValue,
              completedAt: nil, errorMessage: nil
            )
          } catch {
            entry.state = .failed
            entry.errorMessage = "Failed to save resume data: \(error.localizedDescription)"
            entry.completedAt = Date()
            store.updateState(
              id: id, state: entry.state.rawValue,
              completedAt: entry.completedAt, errorMessage: entry.errorMessage
            )
          }
        }
      } else {
        entry.state = .cancelled
        entry.errorMessage = "Pause unsupported (server lacks Range support)"
        entry.completedAt = Date()
        store.updateState(
          id: id, state: entry.state.rawValue,
          completedAt: entry.completedAt, errorMessage: entry.errorMessage
        )
      }
      fireListeners()
    }
  }

  /// Resume a paused download from its sidecar resume data.
  ///
  /// Flips `state` to `.downloading` synchronously *before* the
  /// async `resumeDownload` call so a second invocation (rapid
  /// Resume clicks, external listener calling back into resume)
  /// finds the entry no longer `.paused` and bails. Without the
  /// guard we'd race two `WKDownload` instances against the same
  /// partial file.
  public func resume(id: Int64) {
    guard let entry = downloads.first(where: { $0.id == id }),
      entry.state == .paused
    else { return }

    // Private downloads carry their resume blob in memory; public ones
    // read it back from the on-disk sidecar.
    let sidecar = Self.sidecarURL(for: id)
    let resumeData = entry.isPrivate ? entry.privateResumeData : try? Data(contentsOf: sidecar)
    guard let data = resumeData else {
      // Resume data missing or unreadable — treat same as
      // loadFromDB's recovery path.
      entry.state = .failed
      entry.errorMessage = "Resume data missing"
      entry.completedAt = Date()
      store.updateState(
        id: id, state: entry.state.rawValue,
        completedAt: entry.completedAt, errorMessage: entry.errorMessage
      )
      fireListeners()
      return
    }

    // Claim the entry synchronously to block re-entry.
    entry.state = .downloading
    entry.errorMessage = nil
    store.updateState(
      id: id, state: entry.state.rawValue,
      completedAt: nil, errorMessage: nil
    )
    fireListeners()

    Task { @MainActor in
      let newDownload = await resumeWebView.resumeDownload(fromResumeData: data)
      newDownload.delegate = self
      activeByWKDownload[ObjectIdentifier(newDownload)] = id
      entry.wkDownload = newDownload
      // Resume data is "consumed" — once the new download starts, the
      // old blob is stale (a fresh pause would produce its own). If this
      // resumed transfer itself fails, the user restarts from zero. The
      // sidecar remove is a harmless no-op for private downloads (they
      // never wrote one); clearing the in-memory blob is the no-op for
      // public ones.
      try? FileManager.default.removeItem(at: sidecar)
      entry.privateResumeData = nil
      // `decideDestinationUsing` (the resumed-path branch) will
      // install a fresh progress observation, so no setup is
      // needed here.
    }
  }

  /// Remove an entry from both the list and the DB. For active
  /// downloads, cancels the transfer (fire-and-forget) before
  /// dropping the record so WebKit tears down its internal state.
  /// The partial file on disk is left alone — cleanup is the user's
  /// responsibility (and what Finder is for).
  public func remove(id: Int64) {
    guard let entry = downloads.first(where: { $0.id == id }) else { return }
    switch entry.state {
    case .downloading:
      if let wk = entry.wkDownload {
        // Detach first so the didFailWithError callback fires
        // by cancel() lookups the entry we're about to drop
        // and no-ops. Same pattern as pause().
        activeByWKDownload.removeValue(forKey: ObjectIdentifier(wk))
        progressObservations.removeValue(forKey: id)?.invalidate()
        entry.wkDownload = nil
        Task { @MainActor in _ = await wk.cancel() }
      }
      withdrawDestinationPrompt(downloadId: id)
    case .paused:
      try? FileManager.default.removeItem(at: Self.sidecarURL(for: id))
    case .completed, .failed, .cancelled:
      break
    }
    downloads.removeAll { $0.id == id }
    store.delete(id: id)
    fireListeners()
  }

  /// Clear all non-active entries.
  public func clearCompleted() {
    // Keep both downloading and paused rows — only terminal states
    // (completed / failed / cancelled) are considered "done" and
    // eligible for clearing.
    let retainedStates: Set<DownloadState> = [.downloading, .paused]
    downloads.removeAll { !retainedStates.contains($0.state) }
    store.deleteCompleted()
    fireListeners()
  }

  /// Wipe the entire downloads list (SQLite rows + in-memory entries
  /// + KVO observations + resume sidecars + WKDownload references) and
  /// fan out to listeners so the downloads page empties without a relaunch.
  /// Active transfers are cancelled before the row vanishes so KVO
  /// callbacks don't fire against a freed entry.
  public func clearAll() {
    // Cancel each live transfer through its own `WKDownload`. The
    // delegate callback (`download(_:didFailWithError:)`) fires on a
    // later runloop turn; by then `activeByWKDownload` is empty and
    // its guard short-circuits before touching a freed `Download`.
    for entry in downloads where entry.state == .downloading {
      entry.wkDownload?.cancel(nil)
      withdrawDestinationPrompt(downloadId: entry.id)
    }
    // Drop every KVO observation so progress callbacks against soon-
    // to-be-freed `Download` instances can't fire mid-clear.
    for observation in progressObservations.values {
      observation.invalidate()
    }
    progressObservations.removeAll()
    activeByWKDownload.removeAll()
    // Best-effort sidecar cleanup; a missing dir is not an error
    // because paused-then-completed transfers already removed theirs.
    let resumeDir = Self.resumeDir
    if FileManager.default.fileExists(atPath: resumeDir.path) {
      try? FileManager.default.removeItem(at: resumeDir)
    }
    downloads.removeAll()
    store.deleteAll()
    fireListeners()
  }

  // MARK: - Destination prompt

  /// Present an `NSSavePanel` sheet asking the user to confirm the
  /// destination URL for a fresh download. Returns the chosen URL,
  /// or nil if the user cancelled. Subsequent calls queue behind
  /// the currently visible sheet — only one prompt is on screen at
  /// any time, matching the AppKit single-sheet-per-window rule.
  ///
  /// The caller (`decideDestinationUsing`) is suspended on
  /// `withCheckedContinuation` until the panel resolves, so an
  /// unanswered prompt parks the WKDownload indefinitely. That
  /// matches Safari / Firefox behaviour: the byte transfer never
  /// begins until a destination is committed.
  private func presentDestinationPrompt(
    downloadId: Int64, suggested: String, window: NSWindow
  ) async -> URL? {
    await withCheckedContinuation { continuation in
      let request = DestinationPromptRequest(
        downloadId: downloadId, suggested: suggested, window: window,
        continuation: continuation
      )
      pendingDestinationPrompts.append(request)
      drainDestinationPromptQueue()
    }
  }

  /// Drop the destination prompt of a download that has failed or been
  /// removed: there is nothing left to save, so its sheet would only
  /// hold the window greyed for a choice that goes nowhere.
  private func withdrawDestinationPrompt(downloadId: Int64) {
    if let index = pendingDestinationPrompts.firstIndex(where: { $0.downloadId == downloadId }) {
      pendingDestinationPrompts.remove(at: index).resolve(with: nil)
    }
    if let presented = presentedDestinationPrompt,
      presented.request.downloadId == downloadId
    {
      // Ending the sheet runs its completion handler, which resolves
      // the request and presents the next one in the queue.
      presented.request.window.endSheet(presented.panel, returnCode: .cancel)
    }
  }

  private func drainDestinationPromptQueue() {
    guard presentedDestinationPrompt == nil else { return }
    guard !pendingDestinationPrompts.isEmpty else { return }
    let request = pendingDestinationPrompts.removeFirst()

    let panel = NSSavePanel()
    panel.nameFieldStringValue = request.suggested
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    let initialDir = Self.resolveDownloadBaseDir()
    do {
      try FileManager.default.createDirectory(
        at: initialDir, withIntermediateDirectories: true
      )
    } catch {
      logger.warning(
        "[downloads/prompt] failed to ensure download dir exists: \(error.localizedDescription, privacy: .public)"
      )
    }
    panel.directoryURL = initialDir
    // Constrain the type filter only when the suggested extension
    // resolves to a known UTType. Unknown / synthetic extensions
    // (custom installers, archive variants) would otherwise hide
    // their own kind from the user.
    let ext = (request.suggested as NSString).pathExtension
    if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
      panel.allowedContentTypes = [type]
    }

    presentedDestinationPrompt = (request, panel)
    panel.beginSheetModal(for: request.window) { [weak self] response in
      // AppKit fires the completion on the main queue but the
      // closure type isn't `@MainActor`, so re-assert isolation
      // before touching `request` or `self`. The panel is
      // dismissed by AppKit before this callback fires, so the
      // next prompt is free to attach.
      MainActor.assumeIsolated {
        let resolved: URL? = response == .OK ? panel.url : nil
        request.resolve(with: resolved)
        guard let self else { return }
        self.presentedDestinationPrompt = nil
        self.drainDestinationPromptQueue()
      }
    }
  }

  // MARK: - Helpers

  /// Strip path separators and null bytes from a server-supplied
  /// filename. Falls back to a timestamp-based name if the result is
  /// empty or dot-only.
  static func sanitize(filename: String) -> String {
    let cleaned =
      filename
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: "\0", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
      return "download-\(Int(Date().timeIntervalSince1970))"
    }
    return cleaned
  }

  /// Build a non-conflicting destination URL inside the configured
  /// download directory (or `~/Downloads` when the preference is
  /// unset). Adds " (N)" suffix if the filename already exists.
  static func destinationURL(for filename: String) -> URL {
    let downloads = resolveDownloadBaseDir()
    do {
      try FileManager.default.createDirectory(
        at: downloads, withIntermediateDirectories: true
      )
    } catch {
      logger.warning(
        "[downloads/dest] failed to ensure download dir exists: \(error.localizedDescription, privacy: .public)"
      )
    }

    let url = downloads.appendingPathComponent(filename)
    if !FileManager.default.fileExists(atPath: url.path) {
      return url
    }

    let ext = url.pathExtension
    let stem = url.deletingPathExtension().lastPathComponent
    var counter = 1
    while counter < 1_000 {
      let candidate =
        ext.isEmpty
        ? downloads.appendingPathComponent("\(stem) (\(counter))")
        : downloads.appendingPathComponent("\(stem) (\(counter)).\(ext)")
      if !FileManager.default.fileExists(atPath: candidate.path) {
        return candidate
      }
      counter += 1
    }
    // Practically unreachable — return the last candidate anyway.
    return url
  }

  /// Configured default download directory. `defaultDownloadDir` is
  /// stored as a plain path string in preferences (no security-scoped
  /// bookmark) so a directory the user has since deleted falls back
  /// to `~/Downloads` rather than failing the download — the dedup
  /// helper guarantees the resolved URL points at a writable location.
  static func resolveDownloadBaseDir() -> URL {
    let path = PreferencesStore.shared.preferences.defaultDownloadDir ?? ""
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir),
        isDir.boolValue
      {
        return URL(fileURLWithPath: trimmed, isDirectory: true)
      }
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Downloads", isDirectory: true)
  }
}

/// One-shot continuation holder for a destination prompt. `resolve`
/// is idempotent so multiple resume paths can race without violating
/// Swift's continuation contract of "must be called exactly once".
/// A drain-on-detach hook is intentionally not wired today — the
/// single-window invariant means there is no window-disposal event
/// to react to, and the only failure mode (process exit) tears the
/// continuation down with the runtime. Add a drainer alongside any
/// future change that introduces transient host windows.
@MainActor
private final class DestinationPromptRequest {
  let downloadId: Int64
  let suggested: String
  let window: NSWindow
  private var continuation: CheckedContinuation<URL?, Never>?

  init(
    downloadId: Int64, suggested: String, window: NSWindow,
    continuation: CheckedContinuation<URL?, Never>
  ) {
    self.downloadId = downloadId
    self.suggested = suggested
    self.window = window
    self.continuation = continuation
  }

  func resolve(with url: URL?) {
    guard let cont = continuation else { return }
    continuation = nil
    cont.resume(returning: url)
  }
}
