import Foundation
import JavaScriptCore
import Testing

@testable import E05Lib

@Suite("ManifestRewriter.chromeExtensionID")
struct ChromeExtensionIDTests {
  @Test("matches Chromium GenerateId for a known vector")
  func matchesChromiumVector() {
    // Chromium's crx_file id_util_unittest pins
    // GenerateId("test") == "jpignaibiiemhngfjkcpokkamffknabf".
    // Our function base64-decodes first, so feed base64("test").
    #expect(
      ManifestRewriter.chromeExtensionID(fromBase64DERKey: "dGVzdA==")
        == "jpignaibiiemhngfjkcpokkamffknabf")
  }

  @Test("returns a 32-char id in the a-p alphabet")
  func idShapeIsValid() {
    let id = ManifestRewriter.chromeExtensionID(fromBase64DERKey: "dGVzdA==")
    #expect(id?.count == 32)
    #expect(id?.allSatisfy { ("a"..."p").contains($0) } == true)
  }

  @Test("is deterministic for the same key")
  func deterministic() {
    let a = ManifestRewriter.chromeExtensionID(fromBase64DERKey: "aGVsbG8gd29ybGQ=")
    let b = ManifestRewriter.chromeExtensionID(fromBase64DERKey: "aGVsbG8gd29ybGQ=")
    #expect(a != nil)
    #expect(a == b)
  }

  @Test("returns nil for input that isn't base64")
  func rejectsNonBase64() {
    #expect(ManifestRewriter.chromeExtensionID(fromBase64DERKey: "not base64!!!") == nil)
  }
}

@Suite("ManifestRewriter.mv3ToMV2")
struct ManifestRewriterMV2Tests {
  private func withTempDir(_ body: (URL) throws -> Void) rethrows {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("manifest-rewriter-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
  }

  private func writeManifest(_ obj: [String: Any], to dir: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: obj)
    try data.write(to: dir.appendingPathComponent("manifest.json"))
  }

  private func readManifest(_ dir: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
    return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
  }

  @Test("converts an MV3 manifest to MV2 in place and backs up the original")
  func convertsMV3() throws {
    try withTempDir { dir in
      try writeManifest(
        [
          "manifest_version": 3,
          "name": "Test",
          "version": "1.0",
          "action": ["default_popup": "popup.html"],
          "background": ["service_worker": "bg.js"],
          "host_permissions": ["https://example.com/*"],
          "permissions": ["storage"],
        ], to: dir)

      let changed = try ManifestRewriter.mv3ToMV2(at: dir)
      #expect(changed)

      let m = try readManifest(dir)
      #expect(m["manifest_version"] as? Int == 2)
      // action → browser_action (rename)
      #expect(m["action"] == nil)
      #expect(m["browser_action"] != nil)
      // service_worker → page/persistent
      let bg = m["background"] as? [String: Any]
      #expect(bg?["service_worker"] == nil)
      #expect(bg?["page"] as? String == "_e05_bg.html")
      #expect(bg?["persistent"] as? Bool == false)
      // host_permissions merged into permissions
      #expect(m["host_permissions"] == nil)
      let perms = m["permissions"] as? [String] ?? []
      #expect(perms.contains("storage"))
      #expect(perms.contains("https://example.com/*"))

      // The original MV3 manifest is preserved next to it, and the
      // synthesized background page + shim are written.
      let fm = FileManager.default
      #expect(fm.fileExists(atPath: dir.appendingPathComponent("manifest.json.e05-original").path))
      #expect(fm.fileExists(atPath: dir.appendingPathComponent("_e05_bg.html").path))
      #expect(fm.fileExists(atPath: dir.appendingPathComponent("_e05_bg_shim.js").path))
    }
  }

  @Test("allows blob: workers unless the extension sets worker-src")
  func allowsBlobWorkers() throws {
    try withTempDir { dir in
      try writeManifest(
        [
          "manifest_version": 3, "name": "Test", "version": "1.0",
          "content_security_policy": [
            "extension_pages": "script-src 'self' 'wasm-unsafe-eval'; object-src 'self'"
          ],
        ], to: dir)
      _ = try ManifestRewriter.mv3ToMV2(at: dir)
      let csp = try readManifest(dir)["content_security_policy"] as? String ?? ""
      #expect(csp.contains("worker-src 'self' blob:"))
    }
    try withTempDir { dir in
      try writeManifest(
        [
          "manifest_version": 3, "name": "Test", "version": "1.0",
          "content_security_policy": ["extension_pages": "script-src 'self'; worker-src 'none'"],
        ], to: dir)
      _ = try ManifestRewriter.mv3ToMV2(at: dir)
      let csp = try readManifest(dir)["content_security_policy"] as? String ?? ""
      #expect(csp.contains("worker-src 'none'"))
      #expect(!csp.contains("blob:"))
    }
  }

  @Test("leaves an MV2 manifest untouched")
  func skipsMV2() throws {
    try withTempDir { dir in
      try writeManifest(
        ["manifest_version": 2, "name": "Test", "version": "1.0"], to: dir)
      #expect(try ManifestRewriter.mv3ToMV2(at: dir) == false)
      #expect(try readManifest(dir)["manifest_version"] as? Int == 2)
    }
  }

  @Test("honors the .e05-skip-rewrite marker")
  func honorsSkipMarker() throws {
    try withTempDir { dir in
      try writeManifest(["manifest_version": 3, "name": "T", "version": "1"], to: dir)
      try Data().write(to: dir.appendingPathComponent(".e05-skip-rewrite"))
      #expect(try ManifestRewriter.mv3ToMV2(at: dir) == false)
      // Untouched: still MV3.
      #expect(try readManifest(dir)["manifest_version"] as? Int == 3)
    }
  }

  @Test("throws when manifest.json is missing")
  func throwsOnMissing() throws {
    try withTempDir { dir in
      #expect(throws: ManifestRewriter.RewriteError.self) {
        try ManifestRewriter.mv3ToMV2(at: dir)
      }
    }
  }

  @Test("throws when manifest.json isn't valid JSON")
  func throwsOnInvalidJSON() throws {
    try withTempDir { dir in
      try Data("{ not json".utf8).write(to: dir.appendingPathComponent("manifest.json"))
      #expect(throws: ManifestRewriter.RewriteError.self) {
        try ManifestRewriter.mv3ToMV2(at: dir)
      }
    }
  }
}

@Suite("ManifestRewriter.bgShimSource")
struct BackgroundShimTests {
  /// A background scope like WebKit's: one namespace under two names,
  /// whose `storage` is a new object on every read.
  private func shimmedContext() throws -> JSContext {
    let context = try #require(JSContext())
    context.evaluateScript(
      """
      var location = { href: 'webkit-extension://test/_e05_bg.html' };
      var chrome = {};
      Object.defineProperty(chrome, 'storage', {
        get: function() { return { local: 'local' }; }, configurable: true,
      });
      var browser = chrome;
      """)
    context.evaluateScript(ManifestRewriter.bgShimSource)
    return context
  }

  @Test("managed storage stays in place beside the real areas")
  func managedStoragePersists() throws {
    let context = try shimmedContext()
    let result = context.evaluateScript(
      """
      browser.storage.managed.onChanged.addListener(function() {});
      browser.storage.local;
      """)
    #expect(context.exception == nil)
    #expect(result?.toString() == "local")
  }

  @Test("managed storage answers empty, or with the defaults asked for")
  func managedStorageGet() throws {
    let context = try shimmedContext()
    let result = context.evaluateScript(
      """
      var found = [];
      function keep(items) { found.push(items); }
      browser.storage.managed.get('policy', keep);
      browser.storage.managed.get({ policy: 1 }, keep);
      browser.storage.managed.get(keep);
      JSON.stringify(found);
      """)
    #expect(result?.toString() == #"[{},{"policy":1},{}]"#)
  }
}

@Suite("ExtensionController.nativeCallerOrigin")
struct NativeCallerOriginTests {
  private let storeID = "aeblfdkhhhdcdjpifhhbdiojplfjncoa"

  private func withExtensionDir(_ name: String, _ body: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("caller-origin-\(UUID().uuidString)")
    let dir = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try body(dir)
  }

  @Test("a store package without a key is named by its store ID")
  func storePackageWithoutKey() throws {
    try withExtensionDir(storeID) { dir in
      #expect(
        ExtensionController.nativeCallerOrigin(extensionDirectory: dir)
          == "chrome-extension://\(storeID)/")
    }
  }

  @Test("an unpacked extension uses the origin saved from its key")
  func savedOrigin() throws {
    try withExtensionDir("my-extension") { dir in
      try Data("chrome-extension://fromkey/\n".utf8)
        .write(to: dir.appendingPathComponent("_e05_caller_origin"))
      #expect(
        ExtensionController.nativeCallerOrigin(extensionDirectory: dir)
          == "chrome-extension://fromkey/")
    }
  }

  @Test("a store package can't name itself with a bundled origin file")
  func bundledOriginIgnored() throws {
    try withExtensionDir(storeID) { dir in
      try Data("chrome-extension://someoneelse/".utf8)
        .write(to: dir.appendingPathComponent("_e05_caller_origin"))
      #expect(
        ExtensionController.nativeCallerOrigin(extensionDirectory: dir)
          == "chrome-extension://\(storeID)/")
    }
  }

  @Test("an unpacked extension whose manifest kept its key is named by it")
  func keyInManifest() throws {
    try withExtensionDir("my-extension") { dir in
      try Data(#"{"manifest_version":2,"key":"AAAA"}"#.utf8)
        .write(to: dir.appendingPathComponent("manifest.json"))
      let id = try #require(ManifestRewriter.chromeExtensionID(fromBase64DERKey: "AAAA"))
      #expect(
        ExtensionController.nativeCallerOrigin(extensionDirectory: dir)
          == "chrome-extension://\(id)/")
    }
  }

  @Test("an unpacked extension without a key has no origin")
  func unpacked() throws {
    try withExtensionDir("my-extension") { dir in
      #expect(ExtensionController.nativeCallerOrigin(extensionDirectory: dir) == nil)
    }
  }
}

@Suite("NativeMessagingHostRegistry")
struct NativeMessagingHostRegistryTests {
  @Test("a host is open only to the origins its manifest lists")
  func allows() {
    let manifest = NativeMessagingManifest(
      name: "host", path: "/host", type: "stdio", description: nil,
      allowedOrigins: ["chrome-extension://listed/"])
    #expect(manifest.allows(callerOrigin: "chrome-extension://listed/"))
    #expect(!manifest.allows(callerOrigin: "chrome-extension://other/"))
    let unlisted = NativeMessagingManifest(
      name: "host", path: "/host", type: "stdio", description: nil, allowedOrigins: nil)
    #expect(!unlisted.allows(callerOrigin: "chrome-extension://listed/"))
  }

  @Test("each browser's manifest is found, in lookup order")
  func manifests() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-hosts-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let roots = try ["a", "missing", "b", "socket"].map { name in
      let dir = root.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      if name != "missing" {
        let type = name == "socket" ? "socket" : "stdio"
        try Data(#"{"name":"host","path":"/\#(name)","type":"\#(type)"}"#.utf8)
          .write(to: dir.appendingPathComponent("host.json"))
      }
      return dir.path
    }
    let found = NativeMessagingHostRegistry.manifests(forHost: "host", in: roots)
    #expect(found.map(\.path) == ["/a", "/b"])
    let missing = roots[1]
    #expect(NativeMessagingHostRegistry.manifests(forHost: "../a/host", in: [missing]).isEmpty)
  }
}
