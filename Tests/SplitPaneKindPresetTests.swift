import Testing

@testable import E05Lib

@Suite("SplitPaneKindPreset")
struct SplitPaneKindPresetTests {
  @Test("an unset, unknown or withdrawn identifier duplicates the focused pane")
  func fallback() {
    #expect(SplitPaneKindPreset.resolve(nil) == .duplicate)
    #expect(SplitPaneKindPreset.resolve("unknown") == .duplicate)
    #expect(SplitPaneKindPreset.resolve("start") == .duplicate)
  }

  @Test("every preset resolves from its own identifier")
  func roundTrip() {
    for preset in SplitPaneKindPreset.allCases {
      #expect(SplitPaneKindPreset.resolve(preset.rawValue) == preset)
    }
  }
}
