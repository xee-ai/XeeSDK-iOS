#if canImport(Testing)

@testable import Xee
import Foundation
import Testing

/// Only the link a Signals reply's go.xee.ai page copies is taken from the clipboard (docs/signals.md).
struct ClipboardClickTests {
    @Test func onlyAGoXeeClickLinkIsOurs() {
        let ours = { (s: String) in ClipboardClick.isOurs(URL(string: s)!) }
        #expect(ours("https://go.xee.ai/c/abc123def456"))
        #expect(!ours("http://go.xee.ai/c/abc123def456"))
        #expect(!ours("https://evil.example/c/abc123def456"))
        #expect(!ours("https://go.xee.ai/c/ABC123DEF456"))
        #expect(!ours("https://go.xee.ai/c/short"))
        #expect(!ours("https://go.xee.ai/bw9uzmwa/reddit-3f2a9c1e"))
    }

    @Test func theOptionIsOffUnlessTheAppTurnsItOn() {
        let off = XeeConfiguration.builder(withAPIKey: "xee_0123456789abcdef0123456789abcdef").build()
        #expect(off.clipboardAttribution == false)
        let on = XeeConfiguration.builder(withAPIKey: "xee_0123456789abcdef0123456789abcdef")
            .with(clipboardAttribution: true)
            .build()
        #expect(on.clipboardAttribution)
    }
}

#endif
