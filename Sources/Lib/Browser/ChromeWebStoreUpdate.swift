import Foundation

/// Asking the Chrome Web Store whether an installed extension has a newer
/// version, the way Chrome's own Update button asks.
enum ChromeWebStoreUpdate {
  static let endpoint = "https://clients2.google.com/service/update2/crx"

  /// `installsource=ondemand` makes this a foreground ask: asked as a
  /// background check the store has answered `noupdate` while handing
  /// the new version to fresh installs (a staged rollout), so an update
  /// would arrive days late. No ping, brand or language: nothing about
  /// the user or their use.
  static func checkRequest(id: String, version: String, chromeVersion: String) -> URLRequest? {
    guard var parts = URLComponents(string: endpoint) else { return nil }
    #if arch(arm64)
      let arch = "arm64"
    #else
      let arch = "x86_64"
    #endif
    let query: [(String, String)] = [
      ("response", "updatecheck"),
      ("os", "mac"),
      ("arch", arch),
      ("prod", "chromecrx"),
      ("prodversion", chromeVersion),
      ("acceptformat", "crx3"),
      ("x", "id=\(id)&v=\(version)&installsource=ondemand&uc"),
    ]
    // `x` is one parameter carrying its own `&` and `=`, which
    // URLQueryItem would leave bare.
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&=+")
    parts.percentEncodedQuery = query.map { name, value in
      name + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }.joined(separator: "&")
    guard let url = parts.url else { return nil }
    var request = URLRequest(url: url)
    request.timeoutInterval = 60
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("fg", forHTTPHeaderField: "X-Goog-Update-Interactivity")
    request.setValue(id, forHTTPHeaderField: "X-Goog-Update-AppId")
    request.setValue("chromecrx-\(chromeVersion)", forHTTPHeaderField: "X-Goog-Update-Updater")
    return request
  }

  /// The version the store offers when it is newer than `current`, nil
  /// when it has nothing newer. Only the `<updatecheck>` element is read:
  /// `status="ok"` also sits on `<app>` for a `noupdate` answer, and the
  /// XML declaration carries its own `version="1.0"`.
  static func offeredVersion(in response: String, newerThan current: String) -> String? {
    guard let range = response.range(of: #"<updatecheck\b[^>]*>"#, options: .regularExpression)
    else { return nil }
    let element = response[range]
    guard element.contains(#"status="ok""#),
      let match = element.range(of: #"\bversion="[^"]+""#, options: .regularExpression)
    else { return nil }
    let version = String(element[match].dropFirst(#"version=""#.count).dropLast())
    return isVersion(version, newerThan: current) ? version : nil
  }

  /// Chrome's dotted version order: up to four integers, missing parts 0.
  static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
    let parts = { (v: String) in v.split(separator: ".").map { Int($0) ?? 0 } }
    let (l, r) = (parts(lhs), parts(rhs))
    for i in 0..<max(l.count, r.count) {
      let (a, b) = (i < l.count ? l[i] : 0, i < r.count ? r[i] : 0)
      if a != b { return a > b }
    }
    return false
  }
}
