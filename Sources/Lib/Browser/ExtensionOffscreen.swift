import WebKit
import os.log

private let logger = Logger(subsystem: LogSubsystem.app, category: "ExtensionOffscreen")

/// Native side of the `chrome.offscreen` polyfill: one windowless web view
/// per extension, loaded from the extension's own configuration so WebKit
/// treats it as an extension page and delivers `runtime.sendMessage` to it.
///
/// WKWebExtension has no `chrome.offscreen`. A no-op stub is not enough:
/// extensions that keep state there (in-situ-translator's translation
/// model) send it messages and fail when nothing answers.
@MainActor
final class ExtensionOffscreen: NSObject, WKScriptMessageHandlerWithReply {
  static let shared = ExtensionOffscreen()
  static let handlerName = "e05Offscreen"

  private var documents: [String: Document] = [:]

  func userContentController(
    _: WKUserContentController,
    didReceive message: WKScriptMessage,
    replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
  ) {
    // Only the extension's own pages carry its origin; a web page or a
    // content script cannot ask on an extension's behalf.
    let origin = message.frameInfo.securityOrigin
    guard
      let context = ExtensionController.shared.controller.extensionContexts.first(where: {
        $0.baseURL.scheme == origin.protocol && $0.baseURL.host == origin.host
      }),
      let body = message.body as? [String: Any],
      let op = body["op"] as? String
    else {
      replyHandler(nil, "offscreen: unknown caller")
      return
    }
    let id = context.uniqueIdentifier
    switch op {
    case "create":
      guard documents[id] == nil else {
        replyHandler(nil, "Only a single offscreen document may be created.")
        return
      }
      guard let path = body["url"] as? String,
        let url = URL(string: path, relativeTo: context.baseURL)?.absoluteURL,
        url.scheme == context.baseURL.scheme, url.host == context.baseURL.host,
        let configuration = context.webViewConfiguration
      else {
        replyHandler(nil, "The offscreen document must belong to this extension.")
        return
      }
      let document = Document(url: url, configuration: configuration) { [weak self] in
        self?.documents.removeValue(forKey: id)
      }
      documents[id] = document
      // Chrome resolves once the page has loaded, and some callers send to
      // it right away without retrying.
      document.load { error in replyHandler(nil, error) }
    case "close":
      close(for: context)
      replyHandler(nil, nil)
    case "has":
      replyHandler(documents[id] != nil, nil)
    default:
      replyHandler(nil, "offscreen: unknown op \(op)")
    }
  }

  /// Drop the extension's document, for unload / disable / reload.
  func close(for context: WKWebExtensionContext) {
    documents.removeValue(forKey: context.uniqueIdentifier)?.tearDown()
  }
}

@MainActor
private final class Document: NSObject, WKNavigationDelegate {
  private let url: URL
  private let web: WKWebView
  private let onGone: () -> Void
  private var loaded: ((String?) -> Void)?

  init(url: URL, configuration: WKWebViewConfiguration, onGone: @escaping () -> Void) {
    self.url = url
    self.onGone = onGone
    // The default `.suspend` freezes a web view that is in no window, so
    // the page would never answer.
    let preferences = configuration.preferences.copy() as? WKPreferences ?? WKPreferences()
    preferences.inactiveSchedulingPolicy = .throttle
    configuration.preferences = preferences
    web = WKWebView(frame: .zero, configuration: configuration)
    super.init()
    web.navigationDelegate = self
  }

  func load(_ completion: @escaping (String?) -> Void) {
    loaded = completion
    web.load(URLRequest(url: url))
    // A load that never commits would leave the caller's startup chain
    // waiting forever and the extension's one slot taken.
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(10))
      guard let self, self.loaded != nil else { return }
      self.fail(URLError(.timedOut))
      self.web.stopLoading()
    }
  }

  func tearDown() {
    finish("The offscreen document was closed.")
    web.navigationDelegate = nil
    web.stopLoading()
  }

  private func finish(_ error: String?) {
    loaded?(error)
    loaded = nil
  }

  private func fail(_ error: Error) {
    logger.error(
      "offscreen \(self.url.absoluteString, privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
    )
    finish(error.localizedDescription)
    onGone()
  }

  func webView(_: WKWebView, didFinish _: WKNavigation!) { finish(nil) }

  func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) { fail(error) }

  func webView(
    _: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error
  ) { fail(error) }

  func webViewWebContentProcessDidTerminate(_: WKWebView) {
    logger.error("offscreen \(self.url.absoluteString, privacy: .public) web process exited")
    finish("The offscreen document's web process exited.")
    onGone()
  }
}
