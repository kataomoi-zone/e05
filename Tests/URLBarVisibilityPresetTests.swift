import Testing

@testable import E05Lib

@Suite("URLBarVisibilityPreset")
struct URLBarVisibilityPresetTests {
  @Test("an unset or unknown identifier resolves to auto-hide")
  func resolveDefault() {
    #expect(URLBarVisibilityPreset.resolve(nil) == .autoHide)
    #expect(URLBarVisibilityPreset.resolve("pinned") == .autoHide)
    #expect(URLBarVisibilityPreset.resolve("off") == .off)
    #expect(URLBarVisibilityPreset.resolve("always") == .always)
  }

  @Test("the session's toggle carries over only while nothing is chosen")
  func carriedOver() {
    #expect(URLBarVisibilityPreset.carriedOver(nil, sessionPinned: true) == "always")
    #expect(URLBarVisibilityPreset.carriedOver(nil, sessionPinned: false) == "autoHide")
    #expect(URLBarVisibilityPreset.carriedOver("off", sessionPinned: true) == nil)
  }
}
