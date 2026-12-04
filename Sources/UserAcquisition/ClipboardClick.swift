//  ClipboardClick.swift
//  XeeSDK
//
//  Created by Xee team.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

extension XeeConfiguration {
    @XeeActor
    static var clipboardAttribution = Self.default.clipboardAttribution
}

/// The go.xee.ai link a Signals reply's page copied before the App Store opened (`https://go.xee.ai/c/<click id>`).
/// Read at most once per installation, only when the app turned `clipboardAttribution` on, and sent with the install
/// (`xee_click`) so the server knows which reply brought it. The link is taken off the clipboard once read.
@XeeActor
enum ClipboardClick {
    private enum Constants {
        static let read = "XeeSDK_User_Acquisition_clipboard_read"
        static let click = "XeeSDK_User_Acquisition_clipboard_click"
    }

    private static let userDefaults = Storage.userDefaults

    /// The link this installation read, reading the clipboard the first time it is asked.
    static func link() async -> String? {
        guard XeeConfiguration.clipboardAttribution else { return nil }
        if userDefaults.bool(forKey: Constants.read) {
            return userDefaults.string(forKey: Constants.click)
        }
        let link = await readClipboard()
        userDefaults.set(true, forKey: Constants.read)
        if let link { userDefaults.set(link, forKey: Constants.click) }
        return link
    }

    /// iOS shows "Allow Paste" when `url` is read, so it is read only when the clipboard holds a link at all.
    @MainActor
    private static func readClipboard() -> String? {
        #if canImport(UIKit) && !os(tvOS) && !os(watchOS)
        let board = UIPasteboard.general
        guard board.hasURLs, let url = board.url, isOurs(url) else { return nil }
        board.items = []
        return url.absoluteString
        #else
        return nil
        #endif
    }

    nonisolated static func isOurs(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host == "go.xee.ai" else { return false }
        let parts = url.path.split(separator: "/")
        guard parts.count == 2, parts[0] == "c" else { return false }
        let id = parts[1]
        return id.count == 12 && id.allSatisfy { ("a" ... "z").contains($0) || ("0" ... "9").contains($0) }
    }
}
