import Foundation
import UniformTypeIdentifiers

/// Represents a pane's address (URL). Determines content type via scheme routing.
///
/// Supported schemes:
/// - `e05://terminal` — terminal pane
/// - `e05://finder[/absolute-path]` — native file-browser pane. The
///   current working directory travels in the URL path, so the address
///   remains a single source of truth for session persistence, sidebar
///   worklane labels, and URL-bar display; `currentPath` decodes it back
///   into a filesystem path.
/// - `e05://settings` — not a pane: Settings opens as a window
///   (open_settings / ⌘,), so this address falls back to a blank browser
/// - `https://...`, `http://...` — browser pane
/// - `file://...` — a local file the browser pane can render. Which
///   local paths reach a pane at all is decided by ``fileRoute(_:)``,
///   not by the scheme alone: directories become finder panes and
///   files WebKit can't display go to the system-default app.
///
/// - `e05://history`, `e05://bookmarks`, `e05://downloads` — native list
///   pages (see ``ListPage``)
public struct PaneAddress: Equatable, Sendable, CustomStringConvertible {
  public let url: URL

  public var description: String { url.absoluteString }

  /// The resolved content kind for this address.
  public var kind: Kind {
    switch url.scheme {
    case Self.internalScheme:
      guard let host = url.host() else { return .unknown }
      switch host {
      case "terminal": return .terminal
      case "finder": return .finder
      case "settings": return .settings
      case "start": return .start
      default: return ListPage(rawValue: host).map(Kind.list) ?? .unknown
      }
    case "https", "http", "about", Self.fileScheme, Self.extensionScheme:
      return .browser
    default:
      return .unknown
    }
  }

  // MARK: - Content Kind

  public enum Kind: Equatable {
    case terminal
    case browser
    case finder
    case settings
    /// Native start page (`e05://start`): a new-pane launcher with
    /// quick actions for terminal / finder; typing a URL switches it
    /// to a browser.
    case start
    case list(ListPage)
    case unknown
  }

  /// A native page listing one of the browser's stores. Its open action
  /// focuses a page already open rather than adding another.
  public enum ListPage: String, CaseIterable, Sendable {
    case history
    case bookmarks
    case downloads

    public var title: String {
      switch self {
      case .history: "History"
      case .bookmarks: "Bookmarks"
      case .downloads: "Downloads"
      }
    }

    public var symbolName: String {
      switch self {
      case .history: "clock"
      case .bookmarks: "bookmark"
      case .downloads: "arrow.down.circle"
      }
    }
  }

  // MARK: - Init

  public init(_ url: URL) {
    self.url = url
  }

  public init?(_ string: String) {
    // `encodingInvalidCharacters: true` lets users type a URL with
    // raw non-ASCII characters (e.g. `e05://finder/.../日本語フォルダ`)
    // and still have it parse: Foundation percent-encodes the invalid
    // bytes before building the URL. Already-encoded input passes
    // through unchanged, so this keeps backward compatibility with
    // any `%E6…`-style address that lands here from session.json.
    guard let url = URL(string: string, encodingInvalidCharacters: true) else {
      return nil
    }
    self.url = url
  }

  // MARK: - Well-known addresses

  public static let internalScheme = "e05"

  /// Scheme WebKit uses for extension-owned resources, e.g.
  /// `webkit-extension://<uuid>/options.html`. Routed to `.browser`
  /// kind so an `Open Options Page` action can open the page as a
  /// regular browser column; the pane's WKWebView is initialized
  /// from the matching `WKWebExtensionContext.webViewConfiguration`,
  /// which `PaneModel.init` resolves through `ExtensionController`.
  public static let extensionScheme = "webkit-extension"

  public static let fileScheme = "file"

  public static let terminal = PaneAddress(URL(string: "\(internalScheme)://terminal")!)
  public static let settings = PaneAddress(URL(string: "\(internalScheme)://settings")!)
  /// Native start page shown for a new pane in place of `about:blank`.
  public static let start = PaneAddress(URL(string: "\(internalScheme)://start")!)

  public static func list(_ page: ListPage) -> PaneAddress {
    PaneAddress(URL(string: "\(internalScheme)://\(page.rawValue)")!)
  }
  /// Blank browser address (no page loaded). Kept as a sentinel so
  /// `PaneModel.isBlank` comparisons stay stable independent of the
  /// user's home URL preference; new-pane creation sites should
  /// reach for ``newPaneHome`` instead so the preference is honoured.
  public static let blankBrowser = PaneAddress(URL(string: "about:blank")!)

  /// Address used when a new browser pane is opened without a target
  /// URL (sidebar `+`, palette `New Browser Pane`, extension fallback,
  /// etc.). Resolves through `PreferencesStore.shared.preferences.homeURL`
  /// at call time so toggling the setting in the Settings window takes
  /// effect on the next new pane without a relaunch. Falls back to
  /// ``blankBrowser`` when the preference is unset or fails to parse —
  /// the start page is its own pane kind (``start``), reached by the
  /// New Start Pane action rather than seeded here.
  @MainActor
  public static var newPaneHome: PaneAddress {
    let home = (PreferencesStore.shared.preferences.homeURL ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !home.isEmpty else { return .blankBrowser }
    // Route through `fromUserInput` so a scheme-less host gets `https://`
    // (matching the URL bar and Brave's homepage field) rather than
    // loading verbatim as a broken relative URL. A value that isn't a
    // URL at all falls back to a blank browser.
    return fromUserInput(home) ?? .blankBrowser
  }

  // MARK: - Finder

  /// Build an `e05://finder<path>` address from an absolute filesystem path.
  /// Empty / non-absolute input falls back to a bare `e05://finder` URL
  /// so the containing pane can substitute the user's home directory.
  ///
  /// `URLComponents` handles percent-encoding automatically, so paths
  /// with spaces, Japanese characters, or other non-ASCII bytes round
  /// trip through `PaneAddress(String)` → `currentPath` without caller
  /// intervention.
  public static func finder(path: String) -> PaneAddress {
    var components = URLComponents()
    components.scheme = internalScheme
    components.host = "finder"
    if path.hasPrefix("/") {
      components.path = path
    }
    // `URLComponents` with scheme + host always produces a valid URL
    // for any String path that starts with `/`; the force-unwrap is
    // safe. The bare `e05://finder` fallback (empty path) is also
    // produced by URLComponents without error.
    return PaneAddress(components.url!)
  }

  /// Filesystem path encoded in this address, percent-decoded.
  /// Returns an empty string for non-finder addresses and for the bare
  /// `e05://finder` root (where the caller should substitute the user's
  /// home directory). The kind guard enforces the contract at the
  /// getter so callers don't accidentally use `/foo` from an
  /// `https://example.com/foo` address as a filesystem path.
  public var currentPath: String {
    guard kind == .finder else { return "" }
    return url.path(percentEncoded: false)
  }

  // MARK: - Local files

  /// Where a `file://` URL should be sent. Only the filesystem can say —
  /// the scheme is the same for a folder, a page, and a disk image.
  public enum FileRoute: Equatable {
    /// Open as a pane: a directory becomes `e05://finder<path>`, a file
    /// WebKit renders stays a `file://` browser address.
    case pane(PaneAddress)
    /// Anything WebKit can't display (archives, binaries, `.docx`, …).
    /// Handed to the system-default app, matching what
    /// `Resources/bin/open` already does for document files.
    case externalOpen(URL)
    /// Nothing on disk at that path. Kept separate from the two above
    /// because each routing site reports it differently.
    case missing(URL)
  }

  /// Types a browser pane can display. Conformances rather than an
  /// extension list, so the OS's type graph does the work: `.svg` arrives
  /// through `.image`, and HTML / `.json` / `.md` / source files through
  /// `.text`.
  private static let webRenderableTypes: [UTType] = [.pdf, .image, .text]

  /// Classify a `file://` URL. Symlinks resolve first so the route and
  /// the read grant that follows it name the same location (`/tmp/x` →
  /// `/private/tmp/x`), matching `FinderPaneView.navigate(to:)`.
  ///
  /// Touches the filesystem, so it belongs at the routing sites rather
  /// than in the pure parsing path.
  ///
  /// `launchingPackages` sends a package (`.app` and the like) to the app
  /// that owns it, as Finder's double-click and `/usr/bin/open` do,
  /// instead of listing its contents.
  public static func fileRoute(_ url: URL, launchingPackages: Bool = false) -> FileRoute {
    let resolved = url.resolvingSymlinksInPath()
    let path = resolved.path(percentEncoded: false)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
      return .missing(resolved)
    }
    if launchingPackages && FinderPaneView.isPackage(resolved) {
      return .externalOpen(resolved)
    }
    if isDirectory.boolValue {
      return .pane(.finder(path: path))
    }
    // `contentTypeKey` consults the file itself, so extension-less and
    // mis-named files are classified by what they are rather than by
    // what they're called.
    guard let type = try? resolved.resourceValues(forKeys: [.contentTypeKey]).contentType,
      webRenderableTypes.contains(where: { type.conforms(to: $0) })
    else {
      return .externalOpen(resolved)
    }
    return .pane(PaneAddress(resolved))
  }

  /// Human-readable rendering of the address for the URL bar.
  ///
  /// Finder addresses decode the path so paths with non-ASCII
  /// characters display as `e05://finder/Users/you/日本語フォルダ`
  /// rather than the percent-encoded `%E6%97%A5%E6%9C%AC…`. All other
  /// kinds fall through to `absoluteString`, which preserves the
  /// existing browser/terminal URL display (browsers historically
  /// surface the percent-encoded form and changing that is out of
  /// scope for the finder work).
  public var displayString: String {
    if kind == .finder && !currentPath.isEmpty {
      return "\(Self.internalScheme)://finder\(currentPath)"
    }
    return url.absoluteString
  }

  /// Schemes the user may *type*. Deliberately wider than what a page
  /// or an extension may open (``webLinkSchemes`` /
  /// ``extensionTabSchemes``): typing `file://` is a first-party act on
  /// the user's own machine, while letting web content name a local
  /// path is not.
  private static let allowedSchemes: Set<String> = [
    internalScheme, "https", "http", "about", fileScheme, extensionScheme,
  ]

  /// Schemes a browser pane may open in a *new* pane in response to a
  /// web-content gesture (`target="_blank"`, `window.open`, Cmd-click,
  /// a notification action URL). Deliberately excludes the `e05`
  /// internal scheme so a page can't spawn a native terminal or finder
  /// pane by linking to `e05://terminal` / `e05://finder`, and
  /// `webkit-extension` so page links can't reach extension resources —
  /// both open only through trusted in-app paths, never arbitrary web
  /// content.
  private static let webLinkSchemes: Set<String> = ["https", "http", "about"]

  /// Build a new-pane address from a URL a browser pane surfaced from
  /// web content. Returns `nil` for any scheme outside
  /// ``webLinkSchemes`` so an untrusted page link can't open a native
  /// `e05://` pane. Callers drop the request on `nil`.
  public static func webLink(_ url: URL) -> PaneAddress? {
    guard let scheme = url.scheme?.lowercased(), webLinkSchemes.contains(scheme) else {
      return nil
    }
    return PaneAddress(url)
  }

  /// Schemes a browser extension may open via `chrome.tabs.create`:
  /// the web schemes plus `webkit-extension` for its own pages (options
  /// / popup HTML). Still excludes the `e05` internal scheme so a
  /// third-party extension — one reachable in a single click from the
  /// Chrome Web Store — can't spawn a native terminal or finder pane.
  private static let extensionTabSchemes: Set<String> = [
    "https", "http", "about", extensionScheme,
  ]

  /// Build a new-tab address from a URL an extension passed to
  /// `chrome.tabs.create`. Returns `nil` for the `e05` internal scheme
  /// (and anything else outside ``extensionTabSchemes``); callers fall
  /// back to a benign home tab rather than routing to a native pane.
  public static func extensionTab(_ url: URL) -> PaneAddress? {
    guard let scheme = url.scheme?.lowercased(), extensionTabSchemes.contains(scheme) else {
      return nil
    }
    return PaneAddress(url)
  }

  /// Parse user input from the URL bar. Adds `https://` if no scheme is
  /// present. Only allows the schemes in ``allowedSchemes`` (e05, https,
  /// http, about, file, webkit-extension); anything else returns nil so
  /// the caller can fall through to a search.
  public static func fromUserInput(_ input: String) -> PaneAddress? {
    let trimmed = input.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return nil }

    // Finder addresses may carry an un-encoded path (spaces, non-ASCII)
    // when typed or path-completed; route them through `finder(path:)`,
    // which percent-encodes, instead of the raw `URL(string:)` below that
    // rejects a space and returns nil. A bare `e05://finder` (empty path)
    // resolves to the home directory downstream.
    let finderPrefix = "\(internalScheme)://finder"
    if trimmed.lowercased().hasPrefix(finderPrefix.lowercased()) {
      let rest = String(trimmed.dropFirst(finderPrefix.count))
      // Require a path boundary so `e05://finderXYZ` isn't mis-routed to
      // the home finder; it falls through to `.unknown` like any other
      // unrecognised host.
      if rest.isEmpty || rest.hasPrefix("/") {
        return finder(path: rest)
      }
    }

    // Already has a scheme — validate it
    if trimmed.contains("://") {
      guard let addr = PaneAddress(trimmed),
        let scheme = addr.url.scheme?.lowercased(),
        allowedSchemes.contains(scheme)
      else { return nil }
      guard addr.url.scheme != scheme else { return addr }
      // `URL` keeps the scheme as typed, and `kind` and the pane's own
      // load path compare it against lower-case names.
      var components = URLComponents(url: addr.url, resolvingAgainstBaseURL: false)
      components?.scheme = scheme
      return components?.url.map(PaneAddress.init)
    }

    // about: scheme uses "about:blank" format (no "://")
    if trimmed.hasPrefix("about:") {
      return PaneAddress(trimmed)
    }

    // Bare word without dot or slash is not a URL (e.g. "hello", "swift concurrency")
    guard trimmed.contains(".") || trimmed.contains("/") else { return nil }

    // Bare hostname/path → default to https
    return PaneAddress("https://" + trimmed)
  }

  /// Whether navigating from one address to another requires content type change.
  ///
  /// The kind comparison covers terminal/browser/finder rebuilds.
  /// The extension-resource bit covers a subtler case both sides
  /// classify as `.browser`: a `webkit-extension://` URL and a
  /// regular `https://` URL share the kind but are bound to
  /// incompatible `WKWebViewConfiguration`s — extension-hosted panes
  /// are constructed from the context's own configuration, and
  /// loading external content into that webView would mix the
  /// extension's content world / scheme handlers / API into
  /// non-extension origins. Forcing a pane rebuild whenever the
  /// extension boundary is crossed (in either direction) keeps the
  /// configuration distinction load-bearing.
  public func requiresContentSwitch(to other: PaneAddress) -> Bool {
    if kind != other.kind { return true }
    return isExtensionResource != other.isExtensionResource
  }

  /// Whether this address points at extension-owned resources
  /// (`webkit-extension://<uuid>/...`). Drives the
  /// `requiresContentSwitch` extension-boundary check.
  public var isExtensionResource: Bool {
    url.scheme == Self.extensionScheme
  }

  /// Parse user input as a direct-navigable address.
  ///
  /// Accepts two shapes:
  /// 1. Explicit-scheme inputs (`https://…`, `http://…`, `e05://…`,
  ///    `about:…`) that resolve to a known `Kind`.
  /// 2. Bare hostname inputs that *look* like a domain or IP —
  ///    Brave/Chromium behavior, where `httpbin.org` or
  ///    `192.168.1.1:8080` navigates directly while `hello world`
  ///    falls through to search. Heuristic: no whitespace, the
  ///    host portion contains a dot, and the last dot-separated
  ///    label is either 2+ alphabetic characters (TLD-ish) or
  ///    all digits (IPv4 octet).
  ///
  /// This matches Chromium's well-known "omnibox treats
  /// `README.md` as `https://README.md/`" quirk: `.md` is a real
  /// ccTLD and the heuristic can't distinguish filename intent
  /// from hostname intent. The URL bar mitigates this by showing
  /// the search suggestion alongside the Open URL row, so the
  /// user can still pick search explicitly.
  public static func asDirectNavigation(_ input: String) -> PaneAddress? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    // `file://` paths routinely contain spaces (`~/My Documents/…`), and
    // the whitespace guard below exists to keep prose out of the Open URL
    // row — a concern that doesn't apply to an explicit local-file
    // scheme. Without this exemption a spaced path produces no Open URL
    // row, the search row takes the auto-selected top slot, and Enter
    // sends the user's filesystem path to the search engine.
    if trimmed.lowercased().hasPrefix("\(fileScheme)://") {
      return fromUserInput(trimmed)
    }

    guard !trimmed.contains(where: { $0.isWhitespace }) else { return nil }

    // Explicit-scheme path. `fromUserInput` has already filtered
    // out disallowed schemes (ftp://, javascript://, …), so a nil
    // here means the input doesn't parse as a URL at all and
    // should fall through to search. Kind can still be `.unknown`
    // for an `e05://` URL whose host doesn't map to a pane type
    // (retired addresses, typos) — let those through so the URL
    // bar offers a direct-open row and the pane lands on the
    // blank-browser fallback inside `PaneModel.init(.unknown)`.
    // Silently converting a typed URL to a search query the way a
    // bare word falls through to DuckDuckGo wouldn't match how
    // mainstream browsers treat typed-but-unreachable URLs.
    if trimmed.contains("://") || trimmed.hasPrefix("about:") {
      return fromUserInput(trimmed)
    }

    // Bare hostname path — must plausibly be a domain or IP.
    guard looksLikeHostname(trimmed) else { return nil }
    return fromUserInput(trimmed)
  }

  /// Heuristic: does `input` look like a bare hostname (optionally
  /// with port/path/query)? Called only from `asDirectNavigation`.
  /// Assumes `input` is already trimmed and whitespace-free.
  private static func looksLikeHostname(_ input: String) -> Bool {
    // Strip path/query/fragment to isolate the host[:port] portion.
    let hostAndPort = input.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
    // Strip port.
    let host =
      hostAndPort.split(separator: ":", maxSplits: 1).first.map(String.init)
      ?? String(hostAndPort)

    guard host.contains(".") else { return false }
    // Reject leading/trailing dots (`example.`, `.com`) — those
    // are typographically more like a sentence fragment.
    guard !host.hasPrefix("."), !host.hasSuffix(".") else { return false }

    let labels = host.split(separator: ".")
    guard let last = labels.last else { return false }
    let isTLDish = last.count >= 2 && last.allSatisfy(\.isLetter)
    let isIPv4Octet = !last.isEmpty && last.allSatisfy(\.isNumber)
    return isTLDish || isIPv4Octet
  }

  // MARK: - Search

  /// Placeholder substituted with the percent-encoded query when
  /// resolving the user's `searchTemplate` preference. Kept as a
  /// separate constant so the URL bar's "this row is a search"
  /// detection (`isSearchQuery`) and the address builder
  /// (`searchURL`) stay in sync — changing the marker only needs
  /// one edit here.
  private static let searchPlaceholder = "{query}"

  /// Whether `urlString` was produced by ``searchURL(query:)``. URL-bar
  /// UI branches on this to render a magnifying-glass icon for search
  /// rows instead of the search engine's own favicon — so the row
  /// reads as "run a search" rather than "navigate to duckduckgo.com".
  /// Derived from the current `searchTemplate` preference so the
  /// detection tracks template changes without a restart.
  ///
  /// `!prefix.isEmpty` blocks the catastrophic "match every URL"
  /// failure mode that would happen if the template happens to start
  /// with the placeholder.
  @MainActor
  public static func isSearchQuery(urlString: String) -> Bool {
    let template = PreferencesStore.shared.preferences.searchTemplate
    guard let placeholderRange = template.range(of: searchPlaceholder) else {
      return false
    }
    let prefix = template[..<placeholderRange.lowerBound]
    return !prefix.isEmpty && urlString.hasPrefix(prefix)
  }

  /// Build a browser address for a search query using the current
  /// `searchTemplate` preference. Returns `nil` when the template is
  /// malformed (no `{query}` placeholder) or the encoded query fails,
  /// so callers see the same "no search" signal as before regardless
  /// of which engine the user picked.
  @MainActor
  public static func searchURL(query: String) -> PaneAddress? {
    let template = PreferencesStore.shared.preferences.searchTemplate
    guard template.contains(searchPlaceholder) else { return nil }
    // .urlQueryAllowed keeps `+` unencoded, but servers may interpret it as
    // a space (form encoding). Remove `+` so "C++" encodes to "C%2B%2B".
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove("+")
    guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else {
      return nil
    }
    let urlString = template.replacingOccurrences(of: searchPlaceholder, with: encoded)
    return PaneAddress(urlString)
  }
}
