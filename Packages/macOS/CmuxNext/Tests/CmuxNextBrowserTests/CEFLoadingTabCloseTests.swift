import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Lawrence's 2026-12-01 video: Gmail's popout tab, closed with Cmd-W 0.17 s after it opened, before its first page
/// committed, stayed in the strip, took the pane back and loaded Gmail from scratch: "the Gmail tab is blank, then it
/// draws". A person's close of a tab with no page yet asked Chromium for a close that runs beforeunload
/// (`cmux_shim_try_close`), and the first page's commit dropped that close. A tab with no real page has no
/// beforeunload to run: it closes at once (`CEFTab.close`, Chromium's forced close), as Chrome closes a loading tab.
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFLoadingTabCloseTests {
    /// The popup's browser exists, its first page has not committed: the close does not wait for a page.
    @Test func aTabWhoseFirstPageHasNotCommittedClosesAtOnce() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.createdTab()
        #expect(tab.pageDecidesUserClose() == false, "no page: nothing can refuse the close")
        #expect(ShimLog.tryCloses == 0, "no TryCloseBrowser, whose close the first commit drops")
    }

    /// `window.open` gives the popup its initial about:blank first: still no page that could ask.
    @Test func aTabThatShowsOnlyTheInitialBlankClosesAtOnce() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.createdTab()
        rig.runtime.handle(.loadStart(browser: Rig.browser, url: "about:blank", fromPost: false))
        #expect(tab.pageDecidesUserClose() == false)
        #expect(ShimLog.tryCloses == 0)
    }

    /// The control: once a real page committed, its beforeunload still decides a person's close.
    @Test func aTabWithARealPageStillLetsThePageDecide() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tab = try rig.createdTab()
        rig.runtime.handle(.loadStart(browser: Rig.browser, url: "https://mail.example/#inbox/1", fromPost: false))
        #expect(tab.pageDecidesUserClose())
        #expect(ShimLog.tryCloses == 1)
    }

    // MARK: Rig (as CEFHandoffCloseTests')

    @MainActor final class Rig {
        static let browser: Int32 = 41
        let runtime: CEFRuntime
        let root: URL
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)

        init() throws {
            ShimLog.tryCloses = 0
            root = FileManager.default.temporaryDirectory.appending(path: "cef-loading-close-\(UUID().uuidString)", directoryHint: .isDirectory)
            runtime = CEFRuntime(shim: try ShimLog.library(), storage: CEFProfileStorage(root: root))
        }

        /// A shown tab whose browser exists and whose first page has not committed yet.
        func createdTab() throws -> CEFTab {
            let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            host.add(tab)
            host.ensureCreated(tab)
            let request = try #require(runtime.pendingWindows.keys.first)
            runtime.handle(.afterCreated(browser: Self.browser, request: request, window: 1))
            try #require(tab.browserID == Self.browser)
            tab.container.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            window.contentView?.addSubview(tab.container)
            return tab
        }

        func close() {
            window.contentView?.subviews.forEach { $0.removeFromSuperview() }
            window.closeAfterTest()
            try? FileManager.default.removeItem(at: root)
            // The runtime is `unowned` in its tabs and hosts: each rig lives to the end of the test process.
            Self.kept.append(self)
        }

        static var kept: [Rig] = []
    }
}

/// What the fake shim was asked (the shim is called on the main thread).
private nonisolated enum ShimLog {
    /// `cmux_shim_try_close` calls: a person's close, which runs the page's beforeunload.
    nonisolated(unsafe) static var tryCloses = 0

    static func library() throws -> CEFShimLibrary {
        let version: @convention(c) () -> Int32 = { 28 }
        let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, _, _, _, _, _ in 1 }
        // 0: the page's beforeunload runs first, as for a live page.
        let tryClose: @convention(c) (Int32) -> Int32 = { _ in
            ShimLog.tryCloses += 1
            return 0
        }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_fork_api_version": unsafeBitCast(version, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_create_window": unsafeBitCast(createWindow, to: UnsafeMutableRawPointer.self)
            case "cmux_shim_try_close": unsafeBitCast(tryClose, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }
}
