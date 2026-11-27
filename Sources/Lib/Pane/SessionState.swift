import Foundation
import os.log

private let logger = Logger(subsystem: LogSubsystem.app, category: "Session")

/// Serializable session layout state for save/restore.
///
/// Schema evolution: the synthesized `Codable` init rejects a payload
/// that omits any non-optional stored property, and `load()` treats a
/// decode failure as "drop the whole session" (now quarantining the
/// file first). So a **new field must be added as `Optional` with a
/// nil default** — a non-optional addition makes every existing
/// session.json fail to decode and the user loses their layout on the
/// next launch. Follow the `id` / `name` / `collapsedIds` fields below.
public struct SessionState: Codable, Sendable {
  /// Current on-disk schema version, written into every save. Bump only
  /// on a breaking change; `load` quarantines a file whose version is
  /// higher than this (a newer build's session an older build would
  /// misread) rather than loading a partially-understood layout.
  static let currentSchemaVersion = 2

  /// On-disk schema version. `Optional` (per the schema-evolution rule
  /// above) so a session.json written before this field existed decodes
  /// to `nil` — treated as the original v1 — instead of dropping the
  /// whole session on a missing key.
  public var version: Int? = currentSchemaVersion
  public var workspaces: [WorkspaceState]
  public var focusedWorkspaceIndex: Int
  /// Window-global URL bar visibility. The toggle action flips this
  /// for every pane in lockstep; `.peek` reveals driven by ⌘L on a
  /// single pane are ephemeral and never persisted.
  public var urlBarVisible: Bool = false
  /// Sidebar pin state. Persists the user's choice between
  /// hover-only (false, default) and pinned-open (true) across
  /// restarts. `.hoverPeek` is ephemeral — only explicit pinning
  /// survives a session round-trip.
  public var sidebarPinned: Bool = false
  /// ULID strings of the worklane items (workspaces and / or
  /// columns) the user had collapsed at save time. Stored as a flat
  /// list because ULID's random bits make workspace and column ids
  /// collision-free, so the in-memory set on the sidebar VC can be
  /// rehydrated with one filter pass at restore. `Optional` so the
  /// on-disk payload omits the key entirely when nothing is
  /// collapsed; the in-code reader treats nil and empty as identical.
  public var collapsedIds: [String]?

  /// Every scrollback capture this session still points at. Anything
  /// else in the store is unreachable: a capture's path becomes an
  /// environment variable when the pane's surface is created — the first
  /// time its view enters a window — so a file no `PaneState` names will
  /// never be handed to a shell again.
  var scrollbackIDs: Set<String> {
    Set(
      workspaces
        .flatMap(\.columns)
        .flatMap(\.panes)
        .compactMap(\.terminalScrollbackID))
  }

  public struct WorkspaceState: Codable, Sendable {
    /// Workspace ULID at save time. `Optional` so a session.json
    /// written before id round-trip existed decodes cleanly — the
    /// restore path falls back to a fresh ULID, which one-time
    /// drops any persisted `collapsedIds` entries that referenced
    /// the missing workspace.
    public var id: String?
    /// User-assigned workspace name at save time. `Optional` so a
    /// session.json written before names existed (or by an unnamed
    /// workspace) decodes cleanly to `nil` and restores the
    /// positional "Workspace N" fallback.
    public var name: String?
    public var columns: [ColumnState]
    public var focusedColumnIndex: Int
    /// Scroll position at the time of capture. `Optional` because a
    /// session.json from before anchors existed has a point offset
    /// instead, which no longer means anything once the columns are laid
    /// out against a different window; such a workspace starts with its
    /// focused column brought into view.
    public var scrollAnchor: ScrollAnchor? = nil
  }

  public struct ColumnState: Codable, Sendable {
    /// Column ULID at save time. See `WorkspaceState.id` for the
    /// optionality rationale.
    public var id: String?
    public var panes: [PaneState]
    public var focusedPaneIndex: Int
    public var width: Double
    /// Height ratios relative to the first pane. Empty for single-pane columns.
    public var heightRatios: [Double]
    /// Fold flag at save time. Folded columns persist with `width`
    /// already at the narrow strip value; the pre-fold width lives
    /// in `unfoldedWidth` so a restore can return the column to its
    /// original size on unfold. Both are required keys at decode
    /// time — Codable's auto-synthesised init treats missing
    /// non-Optional keys as an error regardless of the source-level
    /// default, so pre-fold session.json is dropped by `SessionState.load`'s
    /// decode `catch` (logs + returns nil) rather than being decoded
    /// with the defaults filled in.
    public var isFolded: Bool = false
    public var unfoldedWidth: Double = 0
    /// Pin flag at save time. A pinned column persists with its real
    /// `width` (pinning doesn't resize it), so a restore rebuilds the
    /// column at that width and lifts it back into the leading overlay.
    /// Required at decode time for the same Codable reason as
    /// `isFolded` above — adding it bumps the schema, so a session.json
    /// written before this field is dropped by `SessionState.load`'s
    /// decode `catch` and the workspace reseeds fresh.
    public var isPinned: Bool = false
  }

  public struct PaneState: Codable, Sendable {
    public var address: String
    /// Browser page title captured at save time. Primes the sidebar
    /// worklane on restore so browser rows don't flash the hostname
    /// fallback before WKWebView's title KVO settles after page load.
    /// Omitted for terminal panes — ghostty resets titles on restart.
    public var title: String?
    /// `WKWebView.interactionState` blob captured at save time for a
    /// live browser pane. Restores the full native back/forward list
    /// plus scroll/form/SPA state in one shot. `nil` for non-browser
    /// panes, suspended panes (no live web view to read), and sessions
    /// written before this field existed — those fall back to a plain
    /// URL load.
    public var interactionState: Data?
    /// Working directory of a terminal pane's shell at save time,
    /// captured from the `pwd` apprt action (OSC 7 via shell
    /// integration). Restored as the surface's launch directory so the
    /// pane reopens where it was. `nil` for non-terminal panes,
    /// terminals whose shell never reported a directory (no shell
    /// integration), and sessions written before this field existed.
    public var terminalWorkingDirectory: String?
    /// Identifies this pane's scrollback capture under
    /// `dataDir/scrollback/<id>.txt`, replayed into the shell on
    /// restore. Stored as an id rather than the text itself because the
    /// capture can run to hundreds of kilobytes, and only the pane it
    /// belongs to ever reads it. `nil` for non-terminal panes, captures
    /// that came back empty, and sessions written before this field
    /// existed.
    public var terminalScrollbackID: String?
    /// Coding agent conversation still running in a terminal pane at save
    /// time, reported by the agent's hooks. Reopened at the restored
    /// shell's first prompt. `nil` when nothing was running, and for
    /// sessions written before this field existed.
    public var terminalAgentSession: TerminalAgentSession?
  }

  // MARK: - File Path

  /// Production path for the saved session, resolved through
  /// `E05Paths.default.dataDir` so dev (`com.kawarimidoll.e05.debug`)
  /// and release (`com.kawarimidoll.e05`) builds keep separate
  /// session files without code branches. `save()` creates the
  /// directory on demand — `Application Support/<bundle-id>/` is
  /// not guaranteed to exist on first launch.
  private static var sessionFilePath: URL {
    E05Paths.default.dataFile(E05Filenames.session)
  }

  // MARK: - Save

  public func save() {
    let path = Self.sessionFilePath
    let dir = path.deletingLastPathComponent()

    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    } catch {
      logger.error("Failed to create session directory: \(error.localizedDescription)")
      return
    }

    let encoder = JSONEncoder()
    // session.json is machine state, not hand-edited, so skip
    // `.prettyPrinted` — it only inflates a payload that already
    // carries base64 interactionState blobs. `.sortedKeys` stays for
    // deterministic output.
    encoder.outputFormatting = [.sortedKeys]
    let data: Data
    do {
      data = try encoder.encode(self)
    } catch {
      logger.error("Failed to encode session: \(error.localizedDescription)")
      return
    }

    do {
      try data.write(to: path, options: .atomic)
    } catch {
      logger.error("Failed to write session file: \(error.localizedDescription)")
    }
  }

  // MARK: - Load

  public static func load() -> SessionState? {
    load(from: sessionFilePath)
  }

  /// Load and decode a session from an explicit path. `load()` passes
  /// the live `sessionFilePath`; the parameter is a test seam so the
  /// read / quarantine / drop behaviour can be exercised without
  /// touching the user's real session.json.
  static func load(from path: URL) -> SessionState? {
    // Read + decode are wrapped in explicit do/catch so an
    // unreadable / unparseable session.json leaves an audit trail
    // instead of silently disappearing. Returning nil is the
    // existing contract (caller falls back to a fresh layout); the
    // log gives the next launch's investigator a starting point.
    let data: Data
    do {
      data = try Data(contentsOf: path)
    } catch {
      if (error as? CocoaError)?.code != .fileReadNoSuchFile {
        logger.warning(
          "[session/load] could not read \(path.lastPathComponent): \(error.localizedDescription)"
        )
      }
      return nil
    }
    let session: SessionState
    do {
      session = try JSONDecoder().decode(SessionState.self, from: data)
    } catch {
      quarantine(path, reason: "unreadable: \(error.localizedDescription)")
      return nil
    }
    // A `nil` version is a file written before the field existed (= v1).
    // A version higher than we understand means a newer build wrote it,
    // and this build would misread the payload, so quarantine rather
    // than restore a partially-understood, downgraded layout.
    if let v = session.version, v > currentSchemaVersion {
      quarantine(path, reason: "unknown schema version \(v)")
      return nil
    }
    return session
  }

  /// Move an unusable session file aside to a timestamped `.corrupt-*`
  /// sibling so the next autosave (2.5s debounce) can't overwrite the
  /// only copy. Shared by the decode-failure and unknown-version paths.
  /// Mirrors `PreferencesStore.load`.
  private static func quarantine(_ path: URL, reason: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let dest =
      path
      .deletingLastPathComponent()
      .appendingPathComponent("\(path.lastPathComponent).corrupt-\(timestamp)")
    do {
      try FileManager.default.moveItem(at: path, to: dest)
      logger.warning(
        "[session/load] quarantined session.json to \(dest.lastPathComponent, privacy: .public) (\(reason))"
      )
    } catch {
      logger.warning(
        "[session/load] dropping session.json (quarantine failed: \(error.localizedDescription)) (\(reason))"
      )
    }
  }
}

/// Where a workspace's strip is scrolled to, held against a column rather
/// than as a point offset into the strip, so it still points at the same
/// place after the columns have been laid out at other widths or some
/// have come and gone.
///
/// Not a fraction of the column: the edge of the visible band usually
/// rests on the gap before a column rather than inside it (a column is
/// framed with a gutter beside it), and a share of the column's width
/// would drift that gutter every time the width changed.
public struct ScrollAnchor: Codable, Sendable, Equatable {
  /// The first column whose trailing edge is past the band's leading edge.
  public var columnId: String
  /// From that column's leading edge to the band's leading edge. Negative
  /// when the band starts in the gap before the column.
  public var offset: Double
  /// Whether the focused column was wholly inside the band. Only then is
  /// it brought back inside once widths have moved: focus does not follow
  /// a horizontal scroll, and a workspace left looking somewhere else
  /// comes back looking there.
  public var focusSeated: Bool
}
