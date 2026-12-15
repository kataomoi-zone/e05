import Testing
import WebKit

@testable import E05Lib

@Suite("ChromeWebStoreUpdate")
struct ChromeWebStoreUpdateTests {
  private static let header = #"<?xml version="1.0" encoding="UTF-8"?>"#

  @Test("an offered newer version is read from <updatecheck>")
  func offered() {
    let xml =
      Self.header + #"""
        <gupdate protocol="2.0" server="prod"><app appid="x" status="ok"><updatecheck codebase="https://e/x.crx" status="ok" version="0.2.0"/></app></gupdate>
        """#
    #expect(ChromeWebStoreUpdate.offeredVersion(in: xml, newerThan: "0.1.0") == "0.2.0")
  }

  @Test("a real store answer offers its version")
  func realAnswer() {
    let xml =
      Self.header + #"""
        <gupdate xmlns="http://www.google.com/update2/response" protocol="2.0" server="prod"><daystart elapsed_days="7287" elapsed_seconds="79527"/><app appid="hjcilhlnnliiphegbdjiecgepheabjgm" cohort="1::" cohortname="" status="ok"><updatecheck _esbAllowlist="false" codebase="https://clients2.googleusercontent.com/crx/blobs/X/HJCILHLNNLIIPHEGBDJIECGEPHEABJGM_0_3_0_0.crx" fp="1.4e17" hash_sha256="4e17" protected="0" size="3217590" status="ok" version="0.3.0"/></app></gupdate>
        """#
    #expect(ChromeWebStoreUpdate.offeredVersion(in: xml, newerThan: "0.1.0") == "0.3.0")
  }

  @Test("noupdate is not an update, though <app> says ok and the declaration has a version")
  func noUpdate() {
    let xml =
      Self.header + #"""
        <gupdate protocol="2.0" server="prod"><app appid="x" status="ok"><updatecheck status="noupdate"/></app></gupdate>
        """#
    #expect(ChromeWebStoreUpdate.offeredVersion(in: xml, newerThan: "0.1.0") == nil)
  }

  @Test("an offered version that is not newer is ignored")
  func notNewer() {
    let xml = #"<updatecheck status="ok" version="1.9"/>"#
    #expect(ChromeWebStoreUpdate.offeredVersion(in: xml, newerThan: "1.10") == nil)
  }

  @Test("versions compare part by part as numbers")
  func versionOrder() {
    #expect(ChromeWebStoreUpdate.isVersion("1.10", newerThan: "1.9"))
    #expect(ChromeWebStoreUpdate.isVersion("2026.5.1", newerThan: "2026.5"))
    #expect(!ChromeWebStoreUpdate.isVersion("1.0.0", newerThan: "1"))
    #expect(!ChromeWebStoreUpdate.isVersion("0.9", newerThan: "1.0"))
  }
}

@Suite("ExtensionAccess.asksForMore")
@MainActor
struct ExtensionAccessGrowthTests {
  private func access(_ permissions: Set<String>, _ sites: String...) throws -> ExtensionAccess {
    ExtensionAccess(
      permissions: permissions,
      sites: try sites.map { try WKWebExtension.MatchPattern(string: $0) })
  }

  @Test("a site under one already granted is not more")
  func coveredSite() throws {
    let old = try access(["storage"], "*://*/*")
    #expect(!(try access(["storage"], "https://a.example/*")).asksForMore(than: old))
  }

  @Test("a wider site or a new permission is more")
  func more() throws {
    let old = try access(["storage"], "https://a.example/*")
    #expect(try access(["storage"], "*://*/*").asksForMore(than: old))
    #expect(try access(["storage", "tabs"], "https://a.example/*").asksForMore(than: old))
  }
}
