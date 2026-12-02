import AppKit
import CmuxNextTestSupport
@testable import CmuxNextDesign
import ObjectiveC
import Testing

/// A Liquid Glass panel draws from a private SwiftUI graph whose hosting view hears every change of the window's
/// geometry and renders that graph again in the window's next layout pass, also when the panel keeps its place and
/// size. In a window drag that was every glass panel in the window at every step: in a profiled drag of the other Mac
/// (try4 census, 2026-11-30), Home's window laid out 7 glass panels' graph hosts a step at an unchanged size, and their
/// renders took about 0.8 ms of each window step. A panel whose place in the window, size and backing scale are those
/// its graph last heard keeps the graph from hearing the change; a panel that moves or changes size is heard as before.
@MainActor @Suite(.serialized, .closesItsWindows)
struct StillGlassWindowResizeTests {
    final class Root: NSView {
        override var isFlipped: Bool { true }
    }

    struct Rig {
        let window: NSWindow
        let root: Root
        /// Pinned to the top-left corner: a window drag leaves its place and size as they are.
        let still: GlassPanelView
        /// Pinned to the right edge: a width change moves it.
        let moving: GlassPanelView
        /// Pinned to both side edges: a width change resizes it.
        let sized: GlassPanelView
    }

    static func glass(_ title: String, _ frame: NSRect, _ mask: NSView.AutoresizingMask, in root: NSView) -> GlassPanelView {
        let glass = GlassPanelView(style: .regular, cornerRadius: 12)
        glass.frame = frame
        glass.autoresizingMask = mask
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.contentView = NSTextField(labelWithString: title)
        root.addSubview(glass)
        return glass
    }

    static func make() -> Rig {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = Root(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        root.autoresizingMask = [.width, .height]
        window.contentView = root
        let still = glass("Search", NSRect(x: 20, y: 20, width: 140, height: 36), [], in: root)
        let moving = glass("Share", NSRect(x: 740, y: 20, width: 140, height: 36), [.minXMargin], in: root)
        let sized = glass("Message", NSRect(x: 20, y: 540, width: 860, height: 36), [.width, .minYMargin], in: root)
        window.layoutIfNeeded()
        return Rig(window: window, root: root, still: still, moving: moving, sized: sized)
    }

    /// The panel's graph host: the SwiftUI hosting view `NSGlassEffectView` keeps beside its content.
    static func host(of glass: GlassPanelView) -> NSView? {
        glass.materialView.subviews.first { NSStringFromClass(type(of: $0)).contains("HostingView") }
    }

    /// Steps of a window drag: the frame changes, then the window lays out, as AppKit's live resize does in its
    /// tracking loop. Twelve width-only steps, then twelve that change the height too.
    static func drag(_ window: NSWindow, steps: Int = 24) {
        for step in 0..<steps {
            let size = NSSize(width: 892 - 4 * step, height: step < steps / 2 ? 600 : 600 + step)
            window.setContentSize(size)
            window.layoutIfNeeded()
        }
    }

    @Test func aGlassPanelThatKeepsItsPlaceInAWindowDragRendersItsGraphNoMoreAndOneThatMovesOrResizesFollows() throws {
        guard #available(macOS 26.0, *) else { return }
        let rig = Self.make()
        defer { rig.window.closeAfterTest() }
        try #require(rig.still.isLiquidGlass, "SETUP: Liquid Glass on this Mac")
        let still = try #require(Self.host(of: rig.still), "SETUP: the still panel's graph host")
        let moving = try #require(Self.host(of: rig.moving), "SETUP: the moving panel's graph host")
        let sized = try #require(Self.host(of: rig.sized), "SETUP: the sized panel's graph host")

        let layouts = HostLayoutSpy(watching: ["still": still, "moving": moving, "sized": sized])
        defer { layouts.stop() }
        Self.drag(rig.window)
        print("STILL-GLASS steps=24 still=\(layouts["still"]) moving=\(layouts["moving"]) sized=\(layouts["sized"])")
        #expect(layouts["moving"] >= 24, "SETUP: AppKit renders a moving panel's graph at each step (\(layouts["moving"]) of 24)")
        #expect(layouts["sized"] >= 24, "SETUP: and a resized panel's (\(layouts["sized"]) of 24)")
        #expect(layouts["still"] == 0, "the panel that kept its place and size rendered its graph in \(layouts["still"]) of 24 window steps")

        // A move of the still panel itself is heard at once, in the same pass.
        layouts.reset()
        rig.still.frame.origin.x += 8
        rig.window.layoutIfNeeded()
        #expect(layouts["still"] >= 1, "moved, its graph renders again (\(layouts["still"]))")

        // From its new place, a window drag again leaves it alone, and a panel that moved back follows too.
        layouts.reset()
        Self.drag(rig.window, steps: 6)
        #expect(layouts["still"] == 0, "at its new place: \(layouts["still"]) renders in 6 steps")
        #expect(layouts["moving"] >= 6, "the moving panel follows each step (\(layouts["moving"]) of 6)")
    }

    /// A panel taken out of its window and put back, or into another window, hears the window it is in: what it
    /// heard last is forgotten when it moves to another window, and its graph host keeps hearing changes after it.
    @Test func aGlassPanelMovedToAnotherWindowHearsThatWindowsChanges() throws {
        guard #available(macOS 26.0, *) else { return }
        let rig = Self.make()
        defer { rig.window.closeAfterTest() }
        try #require(rig.still.isLiquidGlass, "SETUP: Liquid Glass on this Mac")
        let host = try #require(Self.host(of: rig.still), "SETUP: the still panel's graph host")
        Self.drag(rig.window, steps: 4)

        let other = Self.make()
        defer { other.window.closeAfterTest() }
        other.root.addSubview(rig.still)
        other.window.layoutIfNeeded()
        let layouts = HostLayoutSpy(watching: ["still": host])
        defer { layouts.stop() }
        rig.still.frame.origin.y += 10
        other.window.layoutIfNeeded()
        #expect(layouts["still"] >= 1, "in the other window, a move renders its graph (\(layouts["still"]))")

        layouts.reset()
        rig.still.removeFromSuperview()
        rig.root.addSubview(rig.still)
        rig.window.layoutIfNeeded()
        rig.still.frame.size.width += 12
        rig.window.layoutIfNeeded()
        #expect(layouts["still"] >= 1, "back in its window, a resize renders its graph (\(layouts["still"]))")
    }
}

/// Counts `-[NSView layout]` calls of the watched views (test only), by name.
@MainActor
final class HostLayoutSpy {
    private static var counts: [ObjectIdentifier: Int] = [:]
    private static var original: (Method, IMP)?
    private let names: [String: ObjectIdentifier]

    init(watching views: [String: NSView]) {
        names = views.mapValues { ObjectIdentifier($0) }
        Self.counts = Dictionary(uniqueKeysWithValues: names.values.map { ($0, 0) })
        guard Self.original == nil, let method = class_getInstanceMethod(NSView.self, #selector(NSView.layout)) else { return }
        let imp = method_getImplementation(method)
        typealias Fn = @convention(c) (AnyObject, Selector) -> Void
        let call = unsafeBitCast(imp, to: Fn.self)
        let selector = #selector(NSView.layout)
        let block: @convention(block) (AnyObject) -> Void = { view in
            MainActor.assumeIsolated { // main-proof: AppKit lays views out on the main thread
                let id = ObjectIdentifier(view)
                if Self.counts[id] != nil { Self.counts[id, default: 0] += 1 }
            }
            call(view, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        Self.original = (method, imp)
    }

    subscript(name: String) -> Int { names[name].flatMap { Self.counts[$0] } ?? -1 }

    func reset() { for id in names.values { Self.counts[id] = 0 } }

    func stop() {
        if let (method, imp) = Self.original { method_setImplementation(method, imp) }
        Self.original = nil
        Self.counts = [:]
    }
}
