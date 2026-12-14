import SwiftUI
import Testing

@testable import TrayNook

@Suite("Layout editor actions")
struct LayoutPresentationTests {
  @Test("The editor names system controls individually and keeps app names intact")
  func labels() {
    #expect(PreviewLabel.title(for: "com.apple.controlcenter#com.apple.menuextra.wifi", name: "Control Center") == "Wi-Fi")
    #expect(PreviewLabel.title(for: "com.apple.controlcenter#clock", name: "Control Center") == "Clock")
    #expect(PreviewLabel.title(for: "org.example.sound", name: "Audio Mixer Pro") == "Audio Mixer Pro")
    #expect(PreviewLabel.title(for: "com.apple.other", name: "Other") == "Other")
  }

  @Test("An in-flight operation always has a way to stop and show everything")
  func emergencyAction() {
    for concealed in [false, true] {
      #expect(VisibilityAction(busy: true, concealed: concealed, recovering: true, hasHiddenItems: false) == .stop)
    }
  }

  @Test("Temporary reveal, automatic recovery and an empty layout have distinct actions")
  func visibility() {
    #expect(VisibilityAction(busy: false, concealed: true, recovering: false, hasHiddenItems: true) == .show)
    #expect(VisibilityAction(busy: false, concealed: false, recovering: true, hasHiddenItems: true) == .keepVisible)
    #expect(VisibilityAction(busy: false, concealed: false, recovering: false, hasHiddenItems: true) == .resume)
    #expect(VisibilityAction(busy: false, concealed: false, recovering: false, hasHiddenItems: false) == nil)
  }

  @Test("Horizontal arrows move between sections, following the reading direction")
  func moveBetweenSections() {
    #expect(step(.left, .menuBar) == nil)
    #expect(step(.right, .menuBar) == PreviewMove(destination: .dropdown))
    #expect(step(.left, .dropdown) == PreviewMove(destination: .menuBar))
    #expect(step(.right, .dropdown) == PreviewMove(destination: .alwaysHidden))
    #expect(step(.left, .alwaysHidden) == PreviewMove(destination: .dropdown))
    #expect(step(.right, .alwaysHidden) == nil)
    #expect(step(.right, .dropdown, rtl: true) == PreviewMove(destination: .menuBar))
  }

  @Test("Vertical arrows reorder a single app and stop at list boundaries")
  func order() {
    #expect(step(.up, .dropdown) == PreviewMove(destination: .dropdown, before: "a"))
    #expect(step(.down, .dropdown) == PreviewMove(destination: .dropdown, before: "d"))
    #expect(step(.up, .menuBar, rtl: true) == PreviewMove(destination: .menuBar, before: "a"))
    #expect(step(.down, .menuBar, key: "c") == PreviewMove(destination: .menuBar))
    #expect(step(.down, .dropdown, key: "d") == nil)
    #expect(step(.up, .alwaysHidden, key: "a") == nil)
    #expect(step(.down, .menuBar, key: "missing") == nil)
  }

  private func step(_ direction: MoveCommandDirection, _ zone: Placement, key: String = "b",
    rtl: Bool = false) -> PreviewMove? {
    PreviewMove.step(direction, id: key, from: zone, order: ["a", "b", "c", "d"], rightToLeft: rtl)
  }
}
