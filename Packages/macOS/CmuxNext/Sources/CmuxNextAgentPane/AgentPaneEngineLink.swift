public import CmuxNextEngine
import Foundation

/// The agent pane's side of the engine page's own link (`engine/apps/web/src/cmux/hostLink.ts`):
/// which chat the page shows, and what the app asks it to show.
///
/// - The page reports each route (``EnginePageLocation``). A thread of this computer's engine
///   becomes the pane's chat (``AgentPaneModel/adoptSession(_:)``), so the tab records it: a reopened
///   tab, a deep link, a notification and the native chat actions all find the chat by it.
/// - A pane that holds a chat (a restored tab, `cmux://session/<id>`) or a page (``AgentPaneSeed/engineRoute``:
///   Show Agent Stats' usage page, the providers page) has a target. The target wins over the
///   page's own landing (a new chat in the workspace folder) in three ways, so no boot order loses it:
///   the bridge's workspace answer names it (the landing shows it instead of landing), the page is
///   told it when it reports its first location, and it is told again while a report shows another
///   page, until the page reports the target (at most ``reshows`` times).
@MainActor
public final class AgentPaneEngineLink {
    /// The page or chat the pane holds until the page shows it.
    enum Target: Equatable {
        case route(String)
        case thread(String)
    }

    /// How many times a page that reports another location is told the target again.
    static let reshows = 3

    private weak var bridge: EngineBridge?
    private weak var model: AgentPaneModel?
    /// Where the page is now; nil before the page booted.
    public private(set) var location: EnginePageLocation?
    /// The target, fixed when first read, until the page reports it (then nil).
    private var held: Target?
    private var targetRead = false
    private var sent = 0

    public init() {}

    func attach(_ bridge: EngineBridge, model: AgentPaneModel) {
        self.bridge = bridge
        self.model = model
        bridge.onLocation = { [weak self] location in self?.pageMoved(location) }
        bridge.workspaceTarget = { [weak self] in
            switch self?.target() {
            case .route(let route)?: (route, nil)
            case .thread(let thread)?: (nil, thread)
            case nil: (nil, nil)
            }
        }
    }

    func detach() {
        bridge?.onLocation = nil
        bridge?.workspaceTarget = nil
        bridge = nil
        location = nil
    }

    /// The pane's target: its chat, else its seeded page. Read once (a chat the page adopts later
    /// does not replace it); nil once the page showed it.
    private func target() -> Target? {
        if !targetRead, let model {
            targetRead = true
            if let thread = model.sessionId {
                held = .thread(thread)
            } else if let route = model.seed?.engineRoute {
                held = .route(route)
            }
        }
        return held
    }

    private func pageMoved(_ moved: EnginePageLocation) {
        location = moved
        // A page that loads again (a reload, a crashed page) shows the pane's chat again.
        if moved.boot, targetRead, held == nil, let thread = model?.sessionId {
            (held, sent) = (.thread(thread), 0)
        }
        if let wanted = target() {
            if Self.shows(moved, wanted) {
                held = nil
            } else if sent < Self.reshows {
                sent += 1
                switch wanted {
                case .route(let route): bridge?.navigate(route)
                case .thread(let thread): bridge?.openThread(thread)
                }
                return
            } else {
                // The page stays elsewhere after every resend: the person's page from here.
                held = nil
            }
        }
        if let thread = moved.threadId { model?.adoptSession(thread) }
    }

    /// Whether `location` shows `target`: the chat, or the page's path (its query aside).
    static func shows(_ location: EnginePageLocation, _ target: Target) -> Bool {
        switch target {
        case .thread(let thread): location.threadId == thread
        case .route(let route): location.path == String(route.prefix { $0 != "?" && $0 != "#" })
        }
    }
}
