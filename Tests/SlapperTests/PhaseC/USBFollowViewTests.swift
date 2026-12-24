// USBFollowViewTests.swift — (C-app, UX pass) 設定 › USB › 「插拔時播」: one picker over usb.followSlapPack, packID and
// useVoiceClips (拍打音效包的聲音 by default — SlapMac's "same voice packs but no slapping required" — or the built-in
// USB chime, or a chosen pack); the one caption says what attach and detach will really play; previews use the
// mode pack. Rendered offscreen (RenderHarness), nothing plays.
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Slapper
import SlapCore

@Suite("C-app USB 插拔時播 (view and logic)", .serialized)
@MainActor
struct USBFollowViewTests {
    private func tab(_ m: SlapperModel, advanced: Bool = false) -> RenderHarness {
        RenderHarness(USBSettingsTab(model: m, advancedExpanded: advanced).frame(width: SettingsRootView.width),
                      size: CGSize(width: SettingsRootView.width, height: 1500))
    }

    @Test("reading: follow → 拍打音效包的聲音 (also an older follow + no voice clips), usb → built-in, other → chosen")
    func readSource() {
        var s = SlapperSettings()
        #expect(USBUILogic.source(s) == .slapPack)
        s.usb.useVoiceClips = false
        #expect(USBUILogic.source(s) == .slapPack)
        s.usb.followSlapPack = false
        #expect(USBUILogic.source(s) == .builtIn)
        s.usb.packID = "goat"
        #expect(USBUILogic.source(s) == .chosenPack)
    }

    @Test("writing: each option sets exactly followSlapPack / packID / useVoiceClips as specified")
    func writeSource() {
        var s = SlapperSettings()
        s.usb.followSlapPack = false
        s.usb.useVoiceClips = false
        USBUILogic.apply(.slapPack, to: &s, chosenCandidates: ["whiny", "goat"])
        #expect(s.usb.followSlapPack && s.usb.useVoiceClips && s.usb.packID == "usb")
        USBUILogic.apply(.builtIn, to: &s, chosenCandidates: ["whiny", "goat"])
        #expect(!s.usb.followSlapPack && s.usb.packID == "usb" && s.usb.useVoiceClips)
        // 指定音效包… starts at the slap pack when it is a candidate, else the first other candidate.
        USBUILogic.apply(.chosenPack, to: &s, chosenCandidates: ["goat", "whiny"])
        #expect(!s.usb.followSlapPack && s.usb.packID == "whiny")
        s.usb.packID = "usb"
        USBUILogic.apply(.chosenPack, to: &s, chosenCandidates: ["usb", "goat"])
        #expect(s.usb.packID == "goat")
        // A pack already chosen is kept; with no other pack at all it stays on the built-in chime.
        s.usb.packID = "man"
        USBUILogic.apply(.chosenPack, to: &s, chosenCandidates: ["goat"])
        #expect(s.usb.packID == "man")
        s.usb.packID = "usb"
        USBUILogic.apply(.chosenPack, to: &s, chosenCandidates: ["usb"])
        #expect(s.usb.packID == "usb" && USBUILogic.source(s) == .builtIn)
        // Every option reads back as itself.
        for option in USBUILogic.Source.allCases {
            var t = SlapperSettings()
            USBUILogic.apply(option, to: &t, chosenCandidates: ["whiny", "goat"])
            #expect(USBUILogic.source(t) == option, "\(option)")
        }
    }

    @Test("option labels; the chosen-pack list leaves the built-in chime out (it is its own option)")
    func labels() {
        let packs = Fixture.packs()
        var s = SlapperSettings()
        let whiny = packs.first { $0.id == "whiny" }!.name
        #expect(USBUILogic.label(.slapPack, settings: s, packs: packs) == "拍打音效包的聲音（\(whiny)）")
        #expect(USBUILogic.label(.builtIn, settings: s, packs: packs) == "內建 USB 提示音")
        #expect(USBUILogic.label(.chosenPack, settings: s, packs: packs) == "指定音效包…")
        s.slap.packID = "nope"
        #expect(USBUILogic.label(.slapPack, settings: s, packs: packs) == "拍打音效包的聲音（nope）")
        let ids = USBUILogic.chosenPackCandidates(packs, slot: .usb(.attached, settings: s), hidden: [], current: "goat").map(\.id)
        #expect(!ids.contains("usb") && ids.contains("goat") && ids.contains("whiny"))
    }

    @Test("the caption says what really plays, per direction (不出聲 when the direction is off)")
    func caption() {
        let packs = Fixture.packs()
        var s = SlapperSettings()
        let whiny = packs.first { $0.id == "whiny" }!.name
        let follow = USBUILogic.playsCaption(s, packs: packs)
        let lines = follow.components(separatedBy: "\n")
        #expect(lines.count == 2 && lines[0].hasPrefix("插入時：") && lines[1].hasPrefix("拔除時："), "\(follow)")
        #expect(lines[0].contains(whiny) && lines[0].contains("「拍打」"), "\(follow)")
        #expect(lines[1].contains(whiny) && lines[1].contains("「輕拍」"), "\(follow)")
        s.usb.followSlapPack = false
        let chime = USBUILogic.playsCaption(s, packs: packs)
        #expect(chime.contains("插入時：會播放「USB 插拔」的「USB 插入」") && chime.contains("拔除時：會播放「USB 插拔」的「USB 拔除」"), "\(chime)")
        s.usb.playOnDetach = false
        #expect(USBUILogic.playsCaption(s, packs: packs).hasSuffix("拔除時：不出聲。"))
        s.usb.playOnAttach = false
        #expect(USBUILogic.playsCaption(s, packs: packs) == "插入時：不出聲。\n拔除時：不出聲。")
        // The voice-clip stand-in off: a slap pack without USB sounds falls back to the built-in chime, and says so.
        var old = SlapperSettings()
        old.usb.useVoiceClips = false
        #expect(USBUILogic.playsCaption(old, packs: packs).contains("USB 插拔"), "\(USBUILogic.playsCaption(old, packs: packs))")
    }

    @Test("the tab: picker, caption and previews follow the slap pack by default; the built-in chime switches the mode pack")
    func view() {
        let m = Fixture.model { $0.update { $0.usb.enabled = true } }
        let h = tab(m)
        let whiny = m.packs.first { $0.id == "whiny" }!.name
        let text = h.allText()
        #expect(text.contains("插拔時播") && text.contains("拍打音效包的聲音（\(whiny)）"), "\(text)")
        #expect(text.contains(USBUILogic.playsCaption(m.settings, packs: m.packs, groups: PackManifestIndex.shared.lookup(m.packs))))
        #expect(!text.contains("跟著拍打音效包") && !text.contains("沒有 USB 音效時用語音"))
        #expect(h.press("插入"))
        #expect(UITestProbe.calls.last == "preview packDefault key=usb.attach mode=whiny")
        m.update { USBUILogic.apply(.builtIn, to: &$0, chosenCandidates: []) }
        h.settle()
        #expect(h.allText().contains("內建 USB 提示音"))
        #expect(h.press("插入"))
        #expect(UITestProbe.calls.last == "preview packDefault key=usb.attach mode=usb")
        // 指定音效包… shows the pack picker below.
        m.update { USBUILogic.apply(.chosenPack, to: &$0, chosenCandidates: ["goat"]) }
        h.settle()
        #expect(m.settings.usb.packID == "goat")
        #expect(h.allText().contains("指定音效包…") && h.allText().contains("音效包"))
        #expect(h.press("拔除"))
        #expect(UITestProbe.calls.last == "preview packDefault key=usb.detach mode=goat")
    }
}
