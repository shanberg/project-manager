import AppKit
import QuartzCore
import SwiftUI
import PmLib

/// A project window's content: the project sidebar beside the task column, as a real
/// `NSSplitViewController`.
///
/// The two panes used to be a SwiftUI `HStack` with a fixed-width sidebar, which meant hand-rolling
/// everything AppKit already does here — the vibrancy behind a source list, the collapse animation,
/// the draggable divider, remembering its width, and the titlebar inset that lets the traffic lights
/// sit over the sidebar. A split view controller brings all of that, and it's what lets each pane live
/// in its own hosting controller.
///
@MainActor
final class ProjectSplitViewController: NSSplitViewController {
    private(set) var store: PMStore
    let state: ProjectWindowState
    /// Whether this window opens with its sidebar showing. The first window of a session takes the
    /// persisted preference; later ones start collapsed — a second window is opened to look at another
    /// project *beside* the first, and a second copy of the project list isn't what it's for.
    private let startsWithSidebar: Bool

    private var sidebarItem: NSSplitViewItem!
    private var contentItem: NSSplitViewItem!
    /// The project list, or — in a space's window — the space's frame (`SpaceFrameSidebar`).
    private var sidebarHosting: MeteredHostingController!
    private var bottomBarView: NSView?
    /// The Arc-style frame, for a space's window. docs/spaces.md § The frame.
    private(set) var spaceFrame: SpaceFrame?
    private var spaceFrameStore: CanvasDocumentStore?
    /// The container the content column's two renderers take turns in — see
    /// `ProjectContentPaneController`.
    private let contentPane = ProjectContentPaneController()

    /// Whether this controller is currently holding the shared project scan open. It owns that retain
    /// rather than the sidebar view, because a collapsed split item keeps its view mounted — the view
    /// can't tell it's been hidden, and would go on paying for a scan nobody can see.
    private var holdsProjectScan = false

    /// Keeps `state.sidebarVisible` (and the scan retain) in step with the sidebar item's real collapsed
    /// state, whoever changed it. See where it's installed in `viewDidLoad`.
    private var collapseObservation: NSKeyValueObservation?

    init(store: PMStore, state: ProjectWindowState, startsWithSidebar: Bool) {
        self.store = store
        self.state = state
        self.startsWithSidebar = startsWithSidebar
        super.init(nibName: nil, bundle: nil)
        // Configured as the controller's own would be: it lays out its items' views only (not every
        // subview), side by side. A bare split view arranges every subview and is horizontal, and
        // AppKit's constraint pass reads its first arranged view before there is one — the launch
        // crash of 2026-11-04 (`-[NSSplitView _updateStackConstraints]`, index 0 of an empty array).
        let split = ProjectSplitView()
        split.arrangesAllSubviews = false
        split.isVertical = true
        split.dividerStyle = .thin
        splitView = split
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()

        sidebarHosting = MeteredHostingController(rootView: AnyView(ProjectSidebar(store: store, state: state)))
        sidebarHosting.meterName = "sidebar"
        wireTabModel()
        // The sidebar keeps `.minSize`, and this is the whole reason its collapse animation looks like
        // a sidebar rather than a glitch: while a split item animates, AppKit sizes the pane's content
        // view to its *fitting* width and slides it in from behind the divider. A hosting view with no
        // sizing options has no fitting width to speak of — AppKit gave it 10pt — so all that slid past
        // was a 10pt slice of the middle of the rows. With `.minSize` the pane's content view keeps the
        // width SwiftUI asks for (see `ProjectSidebar`'s frozen layout), and the whole sidebar slides.
        sidebarHosting.sizingOptions = [.minSize]

        // An `NSHostingView` reports its SwiftUI ideal size as an intrinsic size and defends it with
        // the default (500) hugging and compression-resistance priorities — which outrank the split
        // view's own dragging constraints, so the divider simply won't move. Standing both panes down
        // to `.defaultLow` hands the width decision back to the split view, which is what makes the
        // divider draggable and what lets the sidebar honour its min/max thicknesses.
        for view in [sidebarHosting.view, contentPane.view] {
            view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarHosting)
        sidebarItem.minimumThickness = ProjectWindow.sidebarMinWidth
        sidebarItem.maximumThickness = ProjectWindow.sidebarMaxWidth
        sidebarItem.canCollapse = true
        // *Above* the content's. A split view resizes its lowest-priority pane first, so the pane you
        // want to hold still is the one with the higher number — this was the wrong way round, and the
        // sidebar was taking every point the window gained or lost. The sidebar's width is something
        // the user set once, by dragging; resizing a window is not a request to change it.
        sidebarItem.holdingPriority = .defaultLow + 1
        // A sidebar collapses by resizing the *window* by default — show it and the window grows by
        // its width. That is the same coupling from the other side, and it is intolerable for the
        // auto-hide below, which runs mid-drag: the window would fight the edge the user is dragging.
        // With this the window is left alone and the task column takes the space, so the only thing
        // that ever moves a window edge is a hand on it (or `makeRoomForSidebar`, which is asked for).
        sidebarItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView

        contentItem = NSSplitViewItem(viewController: contentPane)
        contentItem.minimumThickness = ProjectWindow.minContentWidth
        contentItem.canCollapse = false
        contentItem.holdingPriority = .defaultLow

        // Both panes run the full height of the window, under the (hidden) titlebar.
        for item in [sidebarItem!, contentItem!] {
            item.allowsFullHeightLayout = true
            // No toolbar and no visible title, so there's no titlebar for AppKit to draw a separator
            // under; the rule below the task header is the app's own, and a second line at the
            // titlebar's bottom edge would sit a few points above it.
            item.titlebarSeparatorStyle = .none
        }

        // The task column runs *beneath* the floating sidebar, with a safe area keeping its content in
        // the clear — the sidebar is a pane of glass over the window's content in the current design,
        // not a column beside it, so the window reads as one surface rather than two abutting ones.
        // This goes on the content item and not the sidebar: it describes what extends under what.
        //
        // The column's own header still declines the *top* safe area, because it deliberately runs up
        // into the titlebar to sit level with the traffic lights. Only the leading inset is wanted here,
        // and that's the one this supplies while the sidebar is showing.
        contentItem.automaticallyAdjustsSafeAreaInsets = true

        // The arrange menu, in the strip along the bottom of the source list. An accessory rather than
        // a bar inside the sidebar's own SwiftUI: AppKit floats it over the list, insets the rows above
        // it, and folds it into the scroll edge effect, none of which a view in the pane can do for
        // itself. It's also what frees the pane of the header bar it used to need.
        let bottomBar = NSSplitViewItemAccessoryViewController()
        let bottomBarHosting = MeteredHostingController(rootView: AnyView(SidebarBottomBar()))
        bottomBarHosting.meterName = "bottomBar"
        // `.minSize` so the accessory takes the bar's own height from SwiftUI rather than being sized
        // by AppKit — the same reason the sidebar itself uses it.
        bottomBarHosting.sizingOptions = [.minSize]
        bottomBar.addChild(bottomBarHosting)
        bottomBar.view = bottomBarHosting.view
        sidebarItem.addBottomAlignedAccessoryViewController(bottomBar)
        bottomBarView = bottomBar.view

        addSplitViewItem(sidebarItem)
        addSplitViewItem(contentItem)

        // One autosave name for every project window: the sidebar's width is a per-app preference, not
        // a per-project one, so dragging it in any window sets it for the next window you open.
        splitView.autosaveName = "PMProjectSplit"
        splitView.dividerStyle = .thin

        // After `addSplitViewItem`, not before: an item that hasn't joined its controller yet has no
        // split view to collapse in, and the assignment is quietly dropped — which is why windows meant
        // to open with the sidebar hidden were opening with it showing. And after the autosave name,
        // because setting that restores the saved subview frames — which record a width *and* a
        // collapsed flag, so a restore lands on top of this and re-opens a sidebar the window asked to
        // start without. Autosave is here for the width; visibility is this window's call.
        sidebarItem.isCollapsed = !startsWithSidebar

        // `state.sidebarVisible` is a mirror of the pane, so it follows the pane rather than being
        // written wherever something happens to collapse it. The two ways round it are exactly the ones
        // above — an autosave restore, and dragging the divider onto the window edge, neither of which
        // goes near `toggleSidebar` — and a stale mirror is visible in the content column, which reads
        // it to decide whether its header has to start clear of the traffic lights. With the sidebar
        // showing and the flag still saying otherwise, the project title was inset past lights that
        // were sitting over the sidebar, leaving a gap the width of them beside the divider.
        collapseObservation = sidebarItem.observe(\.isCollapsed, options: [.initial, .new]) { [weak self] item, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.state.sidebarVisible = !item.isCollapsed
                if !item.isCollapsed { self.collapsedByToggle = false }
                self.syncProjectScan()
                // With the sidebar showing, the traffic lights sit over *it* and a board in the content
                // column needs no inset of its own — the same rule the task column's header follows.
                // Each board asks for that itself (`makeBoard`); the one on screen is told to ask now.
                self.canvasPane?.titlebarDidChange()
            }
        }

        // `queue: nil` so it runs synchronously inside the resize that posted it, rather than a turn of
        // the run loop later — the whole point is to decide within the frame the window is being
        // dragged through.
        resizeObservation = NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification, object: splitView, queue: nil
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                // A divider index means a hand on the divider — the one thing that sets the sidebar's
                // width. Everything else that resizes these subviews is the window changing size, and
                // must not be mistaken for the user asking for a narrower sidebar.
                if note.userInfo?["NSSplitViewDividerIndex"] != nil { self.recordSidebarWidth() }
                self.syncSidebarForAvailableWidth()
            }
        }
    }

    /// Take the sidebar's current width as the width to hold it at.
    private func recordSidebarWidth() {
        guard !sidebarItem.isCollapsed else { return }
        sidebarWidthAtRest = min(max(sidebarItem.viewController.view.frame.width,
                                     ProjectWindow.sidebarMinWidth),
                                 ProjectWindow.sidebarMaxWidth)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        // Seed the divider on a first run. Without an autosaved position the split view splits the
        // available width by holding priority, which hands the sidebar far more than it wants.
        guard !didSeedDividerPosition, !sidebarItem.isCollapsed else { return }
        didSeedDividerPosition = true
        let autosaved = splitView.autosaveName.map {
            UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \($0)") != nil
        } ?? false
        if !autosaved { splitView.setPosition(ProjectWindow.sidebarWidth, ofDividerAt: 0) }
        // The restored width is a width the user dragged to, in some window, at some point — which is
        // exactly what the auto-hide holds the sidebar at. Without this the window would open honouring
        // the default instead of the sidebar in front of the user.
        recordSidebarWidth()
    }

    private var didSeedDividerPosition = false

    /// Identifies the in-flight sidebar animation, so a completion handler that belongs to a toggle
    /// that's already been superseded can't clear `sidebarAnimating` out from under the current one.
    private var settleToken = 0

    // MARK: Auto-hide

    /// The width the user has put the sidebar at. Deliberately *not* re-read from the pane on every
    /// layout: as a window narrows past what fits, the split view squeezes the sidebar before this
    /// code gets a look in, and a threshold measured from the squeezed width would chase itself down
    /// and never fire. It changes when the divider is dragged, and at no other time.
    private var sidebarWidthAtRest = ProjectWindow.sidebarWidth

    /// Whether the sidebar is hidden because the window ran out of room for it, rather than because
    /// somebody asked for it to be hidden. Only the former comes back on its own.
    private var sidebarHiddenForWidth = false

    /// Whether the sidebar was last collapsed by the animated toggle. Only then can showing it animate.
    ///
    /// Every other way it collapses is direct — a window opening with it hidden, the auto-hide, a
    /// divider dragged to the edge — and AppKit's animated reveal of a pane collapsed that way leaves the
    /// item expanded and its pane zero points wide: the sidebar doesn't come, and all that moves is the
    /// task column, by its safe-area inset. It was how every second window's sidebar looked broken,
    /// because only a session's first window opens with it showing. Shown directly once, the pane
    /// animates both ways as normal. `SidebarRevealTests` holds the defect and the way round it.
    ///
    /// Set on the toggle's way to hiding and cleared whenever the pane shows, so the default — any
    /// collapse nobody here animated — is the safe one.
    private var collapsedByToggle = false

    /// Watches the split view's own resizes — see `syncSidebarForAvailableWidth`.
    private var resizeObservation: NSObjectProtocol?

    /// The narrowest this window can be and still show the sidebar at its set width beside a task
    /// column at *its* minimum.
    private var widthNeededForSidebar: CGFloat {
        sidebarWidthAtRest + splitView.dividerThickness + ProjectWindow.minContentWidth
    }

    /// Hide the sidebar when the window is too narrow to hold it beside a usable task column, and give
    /// it back when the window is wide enough again.
    ///
    /// This is the *only* thing window width is allowed to do to the sidebar; short of vanishing, it
    /// stays exactly the width the divider was left at.
    private func syncSidebarForAvailableWidth() {
        guard isViewLoaded, splitView.bounds.width > 0 else { return }
        // A point of slack. Widths land on fractional points, and a sidebar that hides itself because
        // the window came up half a point short is not what "too small" means.
        let hasRoom = splitView.bounds.width + 1 >= widthNeededForSidebar
        // Set directly rather than through the animator: this rides a live resize drag, and a slide
        // that takes a quarter second to catch up with the window edge reads as lag, not animation.
        if !hasRoom, !sidebarItem.isCollapsed {
            sidebarHiddenForWidth = true
            sidebarItem.isCollapsed = true
        } else if hasRoom, sidebarHiddenForWidth, sidebarItem.isCollapsed {
            sidebarHiddenForWidth = false
            sidebarItem.isCollapsed = false
        }
    }

    /// `viewWillLayout` catches the window's own resizes, but a point late: the split view has already
    /// squeezed the sidebar by the time it runs, so the pane visibly narrows for a frame before it
    /// goes. The notification fires as part of that same resize, which is why both are here.
    override func viewWillLayout() {
        super.viewWillLayout()
        syncSidebarForAvailableWidth()
    }

    /// Widen the window enough to show the sidebar, for a window that hasn't the room.
    ///
    /// Asking for the sidebar in a narrow window has to mean something, and the two honest answers are
    /// "squeeze the task column" — which its minimum forbids — and this one. Without it the pane would
    /// appear and the next layout pass would auto-hide it straight back, so the toggle would look
    /// broken in exactly the windows the auto-hide exists for.
    private func makeRoomForSidebar() {
        guard let window = view.window else { return }
        let shortfall = widthNeededForSidebar - splitView.bounds.width
        guard shortfall > 0 else { return }
        var frame = window.frame
        frame.size.width += shortfall
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
    }

    // MARK: What the column shows

    /// This window's tabs. One on the notes is what the window has always been; the rest is new.
    private(set) var tabs = ProjectTabSet()
    /// What both headers draw the bar from. See `ProjectTabModel`.
    let tabModel = ProjectTabModel()

    /// Where the project's board is and what to call it.
    ///
    /// A closure rather than arguments, because a tab is switched from inside this controller — a click
    /// on the bar — and there is nobody to pass them in at that moment. The window supplies it; the
    /// store belongs to the window.
    ///
    /// It used to carry a third member, `create`, for the empty state's button. Nothing asks to have a
    /// canvas made any more: having one is a consequence of opening the project, so the making is
    /// `ensureCanvas` and there is nobody left to press.
    var canvasSource: () -> (url: URL?, name: String?) = { (nil, nil) }

    /// Which renderer is up. Read by the window for its menu checkmark and its width cap.
    var renderer: ProjectRenderer { tabs.selected.view.isBoard ? .canvas : .tasks }

    /// The board the window is showing, if it is showing one.
    var canvasPane: CanvasPaneController? { contentPane.current as? CanvasPaneController }

    // MARK: Driving the tabs

    /// Show this set of tabs. `canvasPending` says the project's board is still being looked for, so a
    /// board tab has to hold still rather than answer — see `ProjectWindowController`.
    func setTabs(_ next: ProjectTabSet, canvasPending pending: Bool = false) {
        // A pane built while the board was still being looked for is a placeholder, and `applySelectedTab`
        // would find it in the cache and show it again for good. Dropped the moment the waiting ends.
        if canvasPending, !pending { contentPane.dropAll() }
        canvasPending = pending
        canvasUnavailable = false
        triedReplacingCanvas = false
        tabs = next
        adoptNotesTab()
        applySelectedTab()
    }

    /// **The notes are the Notes workspace wherever there is a board to keep one** (§7j). Turn a notes
    /// tab — a new window's default, or a row stored before this — into that workspace's chip, making
    /// the workspace if the board hasn't got one, and drop the panes built for what the tabs were.
    ///
    /// The notes tab was the one chip that closed, could not be renamed and could not take a second
    /// card. It used to be converted only on boards PM had just made, which left every existing
    /// project's window with the odd one out. Quiet when there is nothing to adopt into — no board yet,
    /// or none with the project's card on it — which leaves the tab as it was; the next path change
    /// asks again.
    ///
    /// Returns whether anything changed. The caller applies the selection.
    @discardableResult
    private func adoptNotesTab() -> Bool {
        guard tabs.holdsNotesTab, let url = canvasSource().url, let name = notesWorkspace()
        else { return false }
        let changed = tabs.adoptNotes(as: name)
        tabs.include(workspaces: CanvasWorkspaces.names(of: url))
        for id in changed { contentPane.drop(tab: id) }
        return true
    }

    /// The Notes workspace for this window's board, found or made. See
    /// `CanvasProjectNoteCard.notesWorkspace`.
    private func notesWorkspace() -> String? {
        // Only a board already read: this is asked while the window is coming up. `loadBoard` asks again.
        guard let url = canvasSource().url, let board = CanvasStoreRegistry.storeIfReady(for: url)
        else { return nil }
        // Given back a turn later, once the pane built in this pass holds the board itself. It used to
        // be kept for good, which left the board open and polled after its window closed.
        DispatchQueue.main.async { CanvasStoreRegistry.release(board) }
        return CanvasProjectNoteCard.notesWorkspace(on: board.document, at: url,
                                                    resolver: board.resolver)
    }

    /// Set while a board tab has nothing to show *yet* — as opposed to nothing to show.
    private var canvasPending = false

    private func wireTabModel() {
        tabModel.select = { [weak self] id in
            guard let self, id != tabs.selectedID else { return }
            tabs.select(id)
            applySelectedTab()
        }
        tabModel.close = { [weak self] id in
            guard let self, tabs.close(id) else { return }
            // After the switch, not before: the pane being torn down may be the one on screen, and a
            // window with nothing in it for one turn of the run loop flickers.
            applySelectedTab()
            contentPane.drop(tab: id)
        }
        tabModel.move = { [weak self] id, index in
            guard let self else { return }
            tabs.move(id, to: index)
            refreshTabModel()
            // The row's order is part of how the window was left, so it goes to the same place the
            // rest of the tabs do — nothing on screen changed, only what is remembered.
            onRendererChanged?()
        }
        tabModel.openNotes = { [weak self] in self?.openTab(.notes) }
        tabModel.openBoard = { [weak self] in self?.goToCanvas() }
        tabModel.openFrame = { [weak self] id in self?.openTab(.board(.frame(id))) }
        tabModel.openWorkspace = { [weak self] name in self?.openTab(.board(.workspace(name))) }
        tabModel.goToCanvas = { [weak self] in self?.goToCanvas() }
        tabModel.tileAsWorkspace = { [weak self] tiling in self?.tileAsWorkspace(tiling) ?? false }
        tabModel.selectWorkspace = { [weak self] name in self?.selectWorkspace(name) ?? false }
        tabModel.renameWorkspace = { [weak self] name in self?.renameWorkspace(named: name) }
        tabModel.duplicateWorkspace = { [weak self] name in self?.duplicateWorkspace(named: name) }
        tabModel.deleteWorkspace = { [weak self] name in self?.deleteWorkspace(named: name) }
        tabModel.arrangeWorkspace = { [weak self] name, arrangement in self?.arrangeWorkspace(name, arrangement) }
        tabModel.renameTab = { [weak self] id, name in self?.renameTab(id, to: name) }
    }

    /// Open this view in a tab, or go to the tab already showing it.
    ///
    /// **A second chip on one thing is two names for it**, and picking between them is a question with
    /// no answer — so opening what is open is switching to it. That is the same call `WindowManager`
    /// makes for a project that already has a window, and under docs/canvas-workspaces.md §7c it is
    /// what lets the bar be read as the list of what you have open.
    func openTab(_ view: ProjectTabView) {
        // Asking for the notes is asking for the Notes workspace wherever there is one to go to (§7j),
        // so View ▸ New Tab cannot bring back the chip that closed.
        let view = view.isNotesTab
            ? notesWorkspace().map { ProjectTabView.board(.workspace($0)) } ?? view : view
        if let existing = tabs.first(showing: view) {
            tabs.select(existing.id)
        } else {
            tabs.open(view)
        }
        applySelectedTab()
    }

    /// Pop Out from a workspace's chip: its tab up, then every tile out — once the tiles are there,
    /// which for a pane just built for the tab is a turn or more after it is shown. See
    /// `CanvasPaneController.whenInWorkspace`.
    /// Arrange from a workspace's chip or its sidebar row: its tab up, then its tiles dealt out again —
    /// once they are there, as `popOutWorkspace` waits.
    func arrangeWorkspace(_ name: String, _ arrangement: CanvasTiling.Arrangement) {
        openTab(.board(.workspace(name)))
        guard let pane = canvasPane else { return }
        pane.whenInWorkspace(name) { [weak pane] in pane?.board.setArrangement(arrangement) }
    }

    func popOutWorkspace(_ name: String) {
        openTab(.board(.workspace(name)))
        guard let pane = canvasPane else { return }
        pane.whenInWorkspace(name) { [weak pane] in pane?.board.popOutWorkspace() }
    }

    /// Bring up the tab a page carried in from a browser goes to: the one that is up when it is a
    /// workspace or the notes, else the first workspace in the row, else the notes. Never the canvas —
    /// a page dropped on the freeform board lands somewhere nobody is looking.
    func goToWorkspaceForIncomingPage() {
        let view = tabs.selected.view
        if view.workspaceName != nil || view.isNotesTab { return }
        if let open = tabs.tabs.first(where: { $0.view.workspaceName != nil }) {
            tabs.select(open.id)
            applySelectedTab()
            return
        }
        openTab(.notes)
    }

    // MARK: The frame

    /// Always on (2026-11-29). `PMProjectFrameOff` used to give a project window the project list and
    /// the tab row back, and that tab row's first tab was the canvas, which is no longer a place to go.
    static var projectFramesOn: Bool { true }

    /// The frame this window's board should have now: a space's, the project's, or none (a window on a
    /// file that's neither, or a project whose board isn't there yet). Asked at open, on retarget and
    /// when the board's path changes; a frame already over this board stays.
    func syncFrame() {
        let url = canvasSource().url?.standardizedFileURL
        if let frame = spaceFrame, frame.canvasURL.standardizedFileURL == url { return }
        if spaceFrame != nil {
            endSpaceFrame()
            sidebarHosting.rootView = AnyView(ProjectSidebar(store: store, state: state))
        }
        guard let url else { return }
        if let space = Spaces.shared.space(forCanvas: url) {
            useFrame(spaceID: space.id, project: nil)
        } else if Self.projectFramesOn, store.projectKey != nil {
            useFrame(spaceID: nil, project: store)
        }
    }

    /// Put the frame in the sidebar slot, in place of the project list, and the tab row away: the
    /// sidebar is the list of what's open. Shown, so the window opens as the frame.
    private func useFrame(spaceID: String?, project: PMStore?) {
        // Only a board already read; `loadBoard` asks again once it is.
        guard spaceFrame == nil, let url = canvasSource().url,
              let store = CanvasStoreRegistry.storeIfReady(for: url) else { return }
        spaceFrameStore = store
        let frame = SpaceFrame(spaceID: spaceID, project: project, canvas: url, store: store, split: self)
        spaceFrame = frame
        frame.windowState = state
        sidebarHosting.rootView = AnyView(SpaceFrameSidebar(frame: frame))
        frame.presentAddress = { [weak self] in
            guard let self else { return }
            frame.addressInPeek = sidebarItem.isCollapsed
            if sidebarItem.isCollapsed { showPeek(forAddress: true) }
        }
        frame.presentFilter = { [weak self] in
            guard let self, sidebarItem.isCollapsed else { return }
            sidebarItem.isCollapsed = false
        }
        frame.addressDone = { [weak self] in
            guard let self, peekForAddress else { return }
            peekForAddress = false
            if !(peek?.isPointerInside ?? false) { hidePeek() }
        }
        bottomBarView?.isHidden = true
        if !sidebarIsBare { useBareSidebar() }
        tabModel.hidesBar = true
        if sidebarItem.isCollapsed { sidebarItem.isCollapsed = false }
        for case let pane as CanvasPaneController in contentPane.allContent { pane.hidesHeader = true }
    }

    /// Arc's sidebar is the window's own ground, not a plate over it: in a space the sidebar is a
    /// plain pane (no glass) and paints the content's wash itself (`SpaceFrameSidebar`). The same
    /// controller, width and collapse rules; only the item's kind changes.
    private var sidebarIsBare = false

    private func useBareSidebar() {
        sidebarIsBare = true
        let old = sidebarItem!
        let wasCollapsed = old.isCollapsed
        collapseObservation?.invalidate()
        removeSplitViewItem(old)
        let bare = NSSplitViewItem(viewController: sidebarHosting)
        bare.minimumThickness = ProjectWindow.sidebarMinWidth
        bare.maximumThickness = ProjectWindow.sidebarMaxWidth
        bare.canCollapse = true
        bare.holdingPriority = .defaultLow + 1
        bare.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        bare.allowsFullHeightLayout = true
        bare.titlebarSeparatorStyle = .none
        insertSplitViewItem(bare, at: 0)
        sidebarItem = bare
        bare.isCollapsed = wasCollapsed
        splitView.dividerStyle = .thin
        // One ground, as Arc's: no line between the sidebar and the frame round the tiles.
        (splitView as? ProjectSplitView)?.hidesDivider = true
        collapseObservation = bare.observe(\.isCollapsed, options: [.new]) { [weak self] item, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.state.sidebarVisible = !item.isCollapsed
                self.canvasPane?.titlebarDidChange()
            }
        }
    }

    private func toggleSpaceSidebar() {
        hidePeek(animated: false)
        // Folded from the keyboard many times a day, so quick and decelerating, never past its mark.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.duration(0.18)
            context.timingFunction = Motion.Curve.out
            context.allowsImplicitAnimation = true
            sidebarItem.animator().isCollapsed.toggle()
        }
    }

    // MARK: The floating sidebar

    /// The sidebar over the content while it's folded away: up while the pointer is at the window's left
    /// edge, and for ⌘T / ⌘L until the address is done — Arc's. The same model as the docked one.
    private var peek: SidebarPeek?
    private var peekForAddress = false

    func showPeek(forAddress: Bool) {
        guard let frame = spaceFrame, sidebarItem.isCollapsed else { return }
        if forAddress { peekForAddress = true }
        if peek != nil { return }
        let width = max(ProjectWindow.sidebarMinWidth, min(sidebarItem.viewController.view.frame.width > 1
            ? sidebarItem.viewController.view.frame.width : 240, ProjectWindow.sidebarMaxWidth))
        let made = SidebarPeek(content: NSHostingView(rootView: AnyView(SpaceFrameSidebar(frame: frame, inPeek: true,
                                                                                              focusesAddress: peekForAddress))))
        made.onExit = { [weak self] in
            guard let self, !peekForAddress else { return }
            hidePeek()
        }
        let bounds = view.bounds
        let shown = NSRect(x: 6, y: 6, width: width, height: bounds.height - 12)
        // In from 24pt with a fade, not its whole width: it says where it lives without sweeping across
        // the page each time. Under Reduce Motion, the fade alone.
        made.frame = Motion.isReduced ? shown : shown.offsetBy(dx: -24, dy: 0)
        made.alphaValue = 0
        made.autoresizingMask = [.height]
        view.addSubview(made, positioned: .above, relativeTo: nil)
        peek = made
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.isReduced ? Motion.Tempo.quick : 0.18
            context.timingFunction = Motion.Curve.out
            context.allowsImplicitAnimation = true
            made.animator().frame = shown
            made.animator().alphaValue = 1
        }
    }

    func hidePeek(animated: Bool = true) {
        guard let leaving = peek else { return }
        peek = nil
        peekForAddress = false
        guard animated else { return leaving.removeFromSuperview() }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.Tempo.exit
            context.timingFunction = Motion.Curve.exit
            context.allowsImplicitAnimation = true
            if !Motion.isReduced { leaving.animator().frame = leaving.frame.offsetBy(dx: -12, dy: 0) }
            leaving.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated { leaving.removeFromSuperview() } })
    }

    func endSpaceFrame() {
        hidePeek(animated: false)
        showNothingOpen(false, frame: nil)
        guard let frame = spaceFrame else { return }
        frame.stop()
        spaceFrame = nil
        if let store = spaceFrameStore { CanvasStoreRegistry.release(store) }
        spaceFrameStore = nil
        bottomBarView?.isHidden = false
        tabModel.hidesBar = false
        for case let pane as CanvasPaneController in contentPane.allContent { pane.hidesHeader = false }
    }

    /// A space's empty screen over the content, in place of the board (`SpaceNothingOpen`).
    private var nothingOpenView: NSView?

    func showNothingOpen(_ on: Bool, frame: SpaceFrame?) {
        if on, let shown = nothingOpenView {
            // Kept in front: a tab's content is put above everything when it's shown.
            shown.superview?.addSubview(shown, positioned: .above, relativeTo: nil)
            return
        }
        guard on, let frame else {
            nothingOpenView?.removeFromSuperview()
            nothingOpenView = nil
            return
        }
        let host = NSHostingView(rootView: SpaceNothingOpen(frame: frame))
        host.translatesAutoresizingMaskIntoConstraints = false
        let ground = contentPane.view
        ground.addSubview(host, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: ground.topAnchor),
            host.leadingAnchor.constraint(equalTo: ground.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: ground.trailingAnchor),
            host.bottomAnchor.constraint(equalTo: ground.bottomAnchor),
        ])
        nothingOpenView = host
    }

    /// ⌃⇥ / ⌃⇧⇥.
    func cycleTabs(by step: Int) {
        guard tabs.tabs.count > 1 else { return }
        tabs.selectNext(by: step)
        applySelectedTab()
    }

    /// ⌘1…⌘9 — see `ProjectWindowController.selectProjectTabByIndex`. `.max` is "the last one".
    func selectTab(at index: Int) {
        guard tabs.tabs.count > 1 else { return }
        tabs.select(at: index)
        applySelectedTab()
    }

    /// Build (or reveal) the content for the tab that is up, and tell everyone what changed.
    ///
    /// A cut unless `crossing` asks for the zoom between a layout and the canvas. Nothing asks any more
    /// (2026-11-29): the crossing was the board zooming out from under a layout, which is the motion
    /// and the cost a layout is meant not to have.
    func applySelectedTab(crossing: Bool = false) {
        let tab = tabs.selected
        // Read before the swap, because after it this pane is hidden and its board is no longer where
        // the window is looking. See `handOver`.
        let leaving = canvasPane
        let pose = leaving?.departure
        if let existing = contentPane.content(for: tab.id) {
            contentPane.show(existing, for: tab.id)
        } else {
            let made = makeContent(for: tab)
            contentPane.show(made, for: tab.id)
        }
        if crossing { handOver(pose, from: leaving) }
        canvasPane?.focusBoard()
        refreshTabModel()
        // The sidebar reads which layout is up off the selected tab, so it follows the switch here,
        // whatever made it — ⌃⇥ and ⌘1…9 reach this without a tiling changing to tell it.
        spaceFrame?.refresh()
        onRendererChanged?()
    }

    /// Let the pane now on screen draw the crossing the tab switch just made.
    ///
    /// **Only between the canvas and one of its workspaces**, which is the one switch where the two
    /// tabs are showing the same cards arranged two ways — the crossing is *about* those cards, so it
    /// is worth watching them make it. Every other switch shows you different content: another
    /// workspace is a different six cards, the notes are a different card, and a board on another file
    /// is another board. A transition there would be decoration over a cut, and slower than the cut.
    ///
    /// Tabs decide it, not the boards, because that is the sentence: between a workspace and the canvas.
    /// A pane that happens to be tiled for some other reason is not what this is about.
    private func handOver(_ pose: CanvasArrival?, from leaving: CanvasPaneController?) {
        guard let pose, let leaving, let arriving = canvasPane, arriving !== leaving,
              arriving.store.url == leaving.store.url,
              crossesBetweenCanvasAndWorkspace(leaving.focus, arriving.focus)
        else { return }
        arriving.arrive(from: pose)
    }

    private func crossesBetweenCanvasAndWorkspace(_ from: CanvasFocus, _ to: CanvasFocus) -> Bool {
        switch (from, to) {
        case (.whole, .workspace), (.workspace, .whole): return true
        default: return false
        }
    }

    /// The controller a tab needs, made fresh.
    ///
    /// **Every tab in a project window is a board.** The notes are the project's own card tiled alone
    /// (docs/canvas-workspaces.md §7d); everything else is that board at some other scale. So there is
    /// one path here and one fallback, where there used to be two of each.
    private func makeContent(for tab: ProjectTab) -> NSViewController {
        let focus: CanvasFocus = if case .board(let pinned) = tab.view { pinned } else { .note }
        // A board on disk that isn't open yet is read off main first: the tab holds still meanwhile, and
        // is built again when it lands. See `CanvasStoreRegistry.load`.
        if let url = canvasSource().url, !CanvasStoreRegistry.isReady(url),
           FileManager.default.fileExists(atPath: url.path) {
            loadBoard(url)
            return ProjectWaitingPaneController()
        }
        if let pane = makeBoard(focus) { return pane }
        if replaceUnreadableCanvasOnce(), let pane = makeBoard(focus) { return pane }
        return makeBoardless()
    }

    /// The board being read for this window, so a rebuild meanwhile doesn't ask again.
    private var loadingBoard: URL?

    private func loadBoard(_ url: URL) {
        let key = url.standardizedFileURL
        guard loadingBoard != key else { return }
        loadingBoard = key
        CanvasStoreRegistry.load(key) { [weak self] in
            guard let self, loadingBoard == key else { return }
            loadingBoard = nil
            guard canvasSource().url?.standardizedFileURL == key else { return }
            // What waited on the board: the notes tab's workspace, the frame, and the placeholder panes.
            _ = adoptNotesTab()
            syncFrame()
            CanvasSatelliteKeeper.keepingSatellitesOut { self.contentPane.dropAll() }
            applySelectedTab()
        }
    }

    /// The project's canvas is on disk and will not open. Replace it, once.
    ///
    /// **Under the invariant this is not a state to render, it is a file to fix.** A project has a
    /// canvas; a file that will not parse is not one, and the fallback it used to earn — the whole task
    /// column — coupled reaching your tasks to a sidecar file that does not hold them. Nothing is
    /// destroyed: the unreadable file keeps its name with the date on it, and the pane that opens says
    /// so and offers to show it. See `PmLib.replaceUnreadableCanvas`.
    ///
    /// **Once per project per window.** A second failure straight after a replacement is not a broken
    /// canvas — it is a vault that cannot be written to, and writing the file again would not help. So
    /// that falls through to the pane that says so.
    ///
    /// Only the project's own board, never a window opened on somebody's canvas file: `replaceCanvas`
    /// answers nil for those. The declaration is about projects, and a `.canvas` you asked PM to open
    /// is a document you are looking at, not a file the app is entitled to rewrite.
    private func replaceUnreadableCanvasOnce() -> Bool {
        guard !triedReplacingCanvas, canvasSource().url != nil else { return false }
        triedReplacingCanvas = true
        guard let kept = replaceCanvas() else { return false }
        replacementNotice = ("This project's canvas couldn't be read, so Folio made a new one. "
                                 + "Your old board is still in the folder.", kept)
        return true
    }

    /// Set once a replacement has been tried for the project this window is on. Cleared with
    /// `canvasUnavailable`, which is to say whenever the window takes a different project.
    private var triedReplacingCanvas = false

    /// What the next board pane should say about the file it was given, and the file to show for it.
    /// Consumed by the first pane made after a replacement — there is only ever one notice, and saying
    /// it again in every tab would be nagging rather than reporting.
    private var replacementNotice: (message: String, file: URL?)?

    /// What a tab shows when the board could not be put on screen.
    ///
    /// Under the invariant there is no third case: a project has a canvas, and if one is not there yet
    /// it is being made. So this is a wait or a failure, and never a question — the empty state that
    /// used to offer to create one is gone with the ask that needed it.
    ///
    /// **Nothing to show yet is not nothing to show.** A project's canvas path arrives with its first
    /// read of the folder, so for a moment after a switch every project looks like a project without a
    /// board. Answering then puts a whole view on screen and takes it away again. The tab holds still
    /// instead; it is milliseconds, and there is nothing worth saying inside them.
    ///
    /// A canvas that is *on disk* and will not open is the failure, not the wait — making one is no
    /// answer when the file is already there — so that goes straight to the column, as does a creation
    /// that came back empty-handed. See `canvasUnavailable`.
    private func makeBoardless() -> NSViewController {
        guard canvasSource().url == nil, !canvasUnavailable else { return makeTroublePane() }
        if !canvasPending { afterCurrentUpdate { [weak self] in self?.ensureCanvas() } }
        return ProjectWaitingPaneController()
    }

    private func makeBoard(_ focus: CanvasFocus) -> CanvasPaneController? {
        let source = canvasSource()
        guard let url = source.url, let store = try? CanvasStoreRegistry.store(for: url) else {
            // A canvas that won't parse, or a project whose one is not there yet. `makeBoardless`
            // tells those two apart and answers each; File ▸ Open Canvas reports a parse error
            // properly for anyone who went at the file directly.
            return nil
        }
        let pane = CanvasPaneController(store: store, tabs: tabModel)
        pane.openingNotice = replacementNotice
        replacementNotice = nil
        pane.title_ = source.name ?? url.deletingPathExtension().lastPathComponent
        let appearance = self.appearance
        pane.projectColor = appearance.color
        pane.projectTexture = appearance.texture
        pane.trafficLightsAreElsewhere = { [weak self] in self?.sidebarItem.isCollapsed == false }
        pane.focus = focus
        pane.sidebarWidth = { [weak self] in self?.sidebarItem.viewController.view.frame.width ?? 0 }
        pane.setSidebarWidth = { [weak self] width in
            guard let self else { return }
            let clamped = min(max(width, ProjectWindow.sidebarMinWidth), ProjectWindow.sidebarMaxWidth)
            splitView.setPosition(clamped, ofDividerAt: 0)
        }
        pane.focusSpaceAddress = { [weak self] in self?.spaceFrame?.editFrontAddress() }
        pane.revealSidebar = { [weak self] in self?.showPeek(forAddress: false) }
        pane.hidesHeader = spaceFrame != nil
        pane.board.opensNewTab = spaceFrame == nil ? nil : { [weak self] address, front in
            self?.spaceFrame?.openNewCard(address, showing: front)
        }
        pane.board.closesCards = spaceFrame == nil ? nil : { [weak self] ids in self?.spaceFrame?.close(ids) }
        pane.onFrontPageChanged = { [weak self] in self?.spaceFrame?.frontChanged() }
        pane.onTilingChanged = { [weak self] in
            self?.refreshTabModel()
            self?.spaceFrame?.refresh()
        }
        // The away chip: answered against this window's project, read when the menu opens, since a
        // retarget swaps the store under the pane.
        pane.header.showAwayMenu = { [weak self] away, view in
            guard let self else { return }
            AwayAnswers.menu(for: away, store: self.store, switching: true).popUpBelow(view)
        }
        pane.header.showBrowserMenu = { [weak self] view in
            guard let self else { return }
            BrowserWatch.shared.menu(store: self.store)?.popUpBelow(view)
        }
        return pane
    }

    /// What is left when the window cannot show this project: a sentence and how to act on it.
    ///
    /// This is where the task column used to be. It stopped being an answer when the notes became a
    /// card on the board — a fallback that renders the whole application is a second implementation of
    /// it, kept alive by a case that should not exist — and the case itself is gone now: a canvas that
    /// will not parse is replaced rather than fallen back from. See `ProjectTrouble`.
    private func makeTroublePane() -> NSViewController {
        ProjectTroublePaneController(message: troubleMessage)
    }

    private var troubleMessage: ProjectTrouble.Message {
        ProjectTrouble.message(hasProject: store.projectKey != nil,
                               errorMessage: store.errorMessage,
                               goToProjectKeys: ShortcutHint.keys(.quickGoToProject))
    }

    /// Make the project's board if it hasn't got one — supplied by the window, which owns the store.
    ///
    /// A project window needs a canvas the moment it opens now, because its notes are a card on one.
    /// That is the convention `PMStore.openableCanvasPath` has always stated in its own words: a
    /// project is assumed to have a canvas, so opening one is never a two-step ceremony of "make it,
    /// then open it".
    var ensureCanvas: () -> Void = {}

    /// Replace this project's unreadable canvas, and say where the old file was kept — supplied by the
    /// window, which owns the store. Nil when there is nothing to replace, or when the window is
    /// showing a canvas it was opened on rather than a project's own.
    var replaceCanvas: () -> URL? = { nil }

    /// Set once making the board has been tried and failed, so a tab stops waiting for one and shows
    /// the column instead. Cleared when the window takes a different project.
    ///
    /// Load-bearing rather than incidental: with no empty state left to land on, this is the only thing
    /// standing between a vault that cannot be written to and a window that waits for ever.
    private(set) var canvasUnavailable = false

    /// The board could not be made. Told by the window, which is where the error is reported.
    ///
    /// Whatever tab is up, not only the notes: every tab wants a board now, so every tab is waiting on
    /// this answer and every tab has the same fallback.
    func canvasCouldNotBeMade() {
        guard !canvasUnavailable else { return }
        canvasUnavailable = true
        contentPane.drop(tab: tabs.selectedID)
        applySelectedTab()
    }

    /// Say what the bar should now draw. The names of pinned tabs come from the board's own document —
    /// a frame's label is the frame's, not the tab's — so a frame renamed in Obsidian renames the tab
    /// that points at it, and one deleted leaves a tab that says so rather than one that vanishes.
    func refreshTabModel() {
        let board = canvasPane
        tabModel.items = tabs.tabs.map { tab in
            switch tab.view {
            case .board(.whole):
                // The canvas, drawn as a glyph. It has no name because it is not one of the places —
                // it is the board the places are places *in*. See `ProjectTabItem.isCanvas`.
                return ProjectTabItem(id: tab.id, name: "Canvas", isCanvas: true, closable: false)
            case .notes, .board(.note):
                // Nothing opens a `.note` tab — `onOpenInTab` sends the note to a `.notes` tab, which
                // is what a notes tab is. Drawn the same either way, so a stored tab from some future
                // that does open one still says what it is.
                return ProjectTabItem(id: tab.id, name: "Notes")
            case .board(.frame(let node)):
                return ProjectTabItem(id: tab.id, name: board?.frameName(node) ?? "Frame")
            case .board(.workspace(let name)):
                // A workspace's chip is the workspace (§7i), so it does not close — the way to be rid
                // of one is Delete, on this chip's own menu.
                return ProjectTabItem(id: tab.id, name: name, workspaceName: name, closable: false)
            }
        }
        tabModel.selectedID = tabs.selectedID
        (view.window?.windowController as? ProjectWindowController)?.applyTitle()
    }

    // MARK: The workspaces this window has open

    /// **Show the canvas** — the pill's ✕, ⌘−, and ⌘↩ with nothing left to narrow.
    ///
    /// A tab stopped following its board here, and this is what replaced it. The old rule was that a
    /// tab *became* whatever its pane was showing: zoom out of Dashboard and the chip renamed itself to
    /// Canvas, while a second chip was inserted behind it so the workspace you had just left did not
    /// vanish from the window. Three things moved for one gesture, which is where the reflow came from.
    ///
    /// Now nothing moves. A workspace tab is its workspace for as long as the workspace exists (§7i),
    /// so leaving one is not an edit to anything — it is going to a different tab, and the canvas is a
    /// tab. The pane you were in keeps its tiles, so coming back to its chip is instant and exact.
    /// `crossing: false` cuts rather than drawing the crossing: for a caller about to tile a card on
    /// the canvas at once (a space's sidebar), where the crossing would play the board leaving the
    /// layout's tiles — the board between the layout and the card.
    func goToCanvas(crossing: Bool = false) {
        guard tabs.selectedID != tabs.canvasID else { return }
        tabs.select(tabs.canvasID)
        applySelectedTab(crossing: crossing)
    }

    /// **⌘Return, on a board that is not tiled.** Keep this tiling as a workspace and open it.
    ///
    /// Every set of tiles is a workspace and every workspace has a name (§7i), so there is no state
    /// this could produce that is "tiled, but not yet anything" — the act that makes the tiling is the
    /// act that makes the workspace. The name is assigned rather than asked for, because ⌘Return is the
    /// board's fastest gesture and a modal in front of it would be a modal in front of fullscreening a
    /// card. It is renameable in place from its chip the moment it exists.
    ///
    /// **The same cards resume the same workspace rather than making a second.** Otherwise every
    /// ⌘Return on the six cards you always tile would leave another Workspace 7 behind and the row
    /// would fill with copies of one thing. This is the job the volatile untitled workspace used to do,
    /// done by the store instead, and it is what makes retiring that one affordable.
    ///
    /// - Returns: whether the window took it. False leaves the board to tile itself, which is the right
    ///   answer for a board with no canvas file to keep a workspace in.
    func tileAsWorkspace(_ tiling: CanvasViewState.Tiling) -> Bool {
        guard let url = canvasSource().url else { return false }
        let wanted = Set(tiling.ids)
        let existing = CanvasWorkspaces.of(url).first { Set($0.value.ids) == wanted }?.key
        let name = existing ?? WorkspaceNamePrompt.freshName(avoiding: CanvasWorkspaces.names(of: url))
        if existing == nil { CanvasWorkspaces.save(tiling, as: name, for: url) }
        openTab(.board(.workspace(name)))
        return true
    }

    /// Go to the tab already showing this workspace. False when none is, which is the caller's cue to
    /// switch the board it has — see `CanvasPaneController.goToWorkspace(named:)`.
    private func selectWorkspace(_ name: String) -> Bool {
        guard let tab = tabs.first(showing: .board(.workspace(name))), tab.id != tabs.selectedID
        else { return false }
        tabs.select(tab.id)
        applySelectedTab()
        return true
    }

    /// A chip's label, typed into rather than picked from a menu.
    ///
    /// Only a workspace chip has an editable label — the canvas has no name, and the other two are
    /// named after what they show rather than by you — so this is always a rename. It used to fork: a
    /// chip could be a workspace *without* a name, and typing into that one was naming it. §7i retired
    /// the state, and the fork with it.
    func renameTab(_ id: String, to name: String) {
        guard let old = tabs.tabs.first(where: { $0.id == id })?.view.workspaceName else { return }
        renameWorkspace(named: old, to: name)
    }

    /// Rename a workspace, **and carry its chips across with it**.
    ///
    /// §7b accepted that renaming broke a tab pinned to the old name, on the grounds that the name is
    /// the whole of a workspace's identity and a pin that stops resolving lands on the board. That is
    /// still true of pins in *other* windows. It stopped being true here the moment a tab became where
    /// a workspace lives: this window knows every chip on the old name, so it moves them.
    ///
    /// A remove and a save rather than a key change, because there is nothing underneath the name to
    /// re-key. Saved before the old one is removed, so a failure leaves you with both rather than
    /// neither.
    func renameWorkspace(named old: String) {
        guard let url = canvasSource().url, CanvasWorkspaces.tiling(named: old, of: url) != nil,
              let new = WorkspaceNamePrompt.run(titled: "Rename “\(old)”", seed: old)
        else { return }
        renameWorkspace(named: old, to: new)
    }

    /// The rename itself, with the name already decided — typed into the chip, or come back from the
    /// prompt above.
    func renameWorkspace(named old: String, to new: String) {
        guard old != new, let url = canvasSource().url, CanvasWorkspaces.exists(old, of: url) else { return }
        // Renaming *onto* a name is replacing what has it — the save below does not ask, because for
        // the live write-through it must not. See `WorkspaceNamePrompt.confirmReplacing`.
        let replaced = CanvasWorkspaces.tiling(named: new, of: url)
        guard replaced == nil || WorkspaceNamePrompt.confirmReplacing(new) else { return }
        moveWorkspace(from: old, to: new)
        // ⌘Z renames it back, and puts back what the new name replaced.
        registerWorkspaceStep("Rename Layout", undo: { split in
            split.moveWorkspace(from: new, to: old)
            if let replaced { split.putWorkspace(replaced, named: new, opening: false) }
        }, redo: { $0.moveWorkspace(from: old, to: new) })
    }

    /// The rename itself: no question and no undo step, which its callers take care of.
    private func moveWorkspace(from old: String, to new: String) {
        guard let url = canvasSource().url, let tiling = CanvasWorkspaces.tiling(named: old, of: url)
        else { return }
        CanvasWorkspaces.save(tiling, as: new, for: url)
        CanvasWorkspaces.remove(old, for: url)
        CanvasWorkspaces.renameInOrder(old, to: new, for: url)
        for tab in tabs.tabs where tab.view == .board(.workspace(old)) {
            tabs.retarget(tab.id, to: .board(.workspace(new)))
            let pane = contentPane.content(for: tab.id) as? CanvasPaneController
            pane?.focus = .workspace(new)
            pane?.workspaceRenamed(from: old, to: new)
        }
        // A rename onto a name that had a chip of its own has just made two chips saying it.
        closeDuplicateTabs()
        refreshTabModel()
    }

    /// Sweep up after a pass that retargeted tabs in bulk — see `ProjectTabSet.collapseDuplicates`.
    ///
    /// The panes go after the switch rather than before it, which is the order `tabModel.close` uses
    /// and for the same reason: the one being torn down may be the one on screen, and a window with
    /// nothing in it for a turn of the run loop flickers.
    private func closeDuplicateTabs() {
        let closed = tabs.collapseDuplicates()
        guard !closed.isEmpty else { return }
        applySelectedTab()
        for id in closed { contentPane.drop(tab: id) }
    }

    /// Copy a workspace and open the copy — backlog item 10, and the last of §7b.
    ///
    /// You have built a six-tile workspace and want a variant of it; before this the only answer was to
    /// build the variant from scratch. §7b made that shortage sharper rather than easier: a named
    /// workspace is adjusted **live**, so "let me try something without wrecking this one" had nowhere
    /// left to go. It goes here.
    ///
    /// Copied from the store rather than from a board, so a workspace you are not looking at can be
    /// duplicated from its chip. For the one you are in they are the same bytes anyway — the
    /// write-through keeps the durable row level with the screen.
    ///
    /// The copy arrives in its own tab and takes the selection, which is the shape every act that
    /// *makes* a workspace now has, ⌘Return included.
    func duplicateWorkspace(named old: String) {
        guard let url = canvasSource().url,
              let tiling = CanvasWorkspaces.tiling(named: old, of: url)
        else { return }
        let taken = CanvasWorkspaces.names(of: url)
        guard let new = WorkspaceNamePrompt.run(
            titled: "Duplicate “\(old)”",
            seed: WorkspaceNamePrompt.copyName(of: old, avoiding: taken)), new != old
        else { return }
        // The seed counts past the copies that exist; what is typed over it need not.
        guard !taken.contains(new) || WorkspaceNamePrompt.confirmReplacing(new) else { return }
        let replaced = CanvasWorkspaces.tiling(named: new, of: url)
        putWorkspace(tiling, named: new, opening: true)
        registerWorkspaceStep("Duplicate Layout", undo: { split in
            split.dropWorkspace(named: new)
            if let replaced { split.putWorkspace(replaced, named: new, opening: false) }
        }, redo: { $0.putWorkspace(tiling, named: new, opening: true) })
    }

    /// Forget a workspace, **and take its chip with it**.
    ///
    /// Delete is the only verb here that removes a workspace, and since §7i it is the only one that
    /// removes a chip: the row is the list of workspaces, so a chip that outlived its workspace would
    /// be a chip the next refresh puts back. What is on the board is untouched — the cards are where
    /// they were, and the tiles were a view rather than a thing being destroyed.
    ///
    /// **Asked about first**, which it was not for most of this feature's life. The paragraph above is
    /// the whole reason it felt safe to ship without a question, and it is only half the story: the
    /// tiles survive, and the *workspace* — the thing you named so it would be there next month — does
    /// not — so ⌘Z puts it back, and its chip. See `WorkspaceNamePrompt.confirmDelete`.
    func deleteWorkspace(named name: String) {
        guard let url = canvasSource().url, let tiling = CanvasWorkspaces.tiling(named: name, of: url),
              WorkspaceNamePrompt.confirmDelete(name) else { return }
        dropWorkspace(named: name)
        registerWorkspaceStep("Delete Layout",
                              undo: { $0.putWorkspace(tiling, named: name, opening: true) },
                              redo: { $0.dropWorkspace(named: name) })
    }

    /// A layout whose last card has gone — closed, or taken out of it (docs/spaces.md § Cards in
    /// layouts): gone without asking, as an Arc split goes with its last tab. ⌘Z puts it back, from
    /// `tiling` as it was before.
    func dropEmptiedWorkspace(named name: String, was tiling: CanvasViewState.Tiling?) {
        dropWorkspace(named: name)
        guard let tiling else { return }
        registerWorkspaceStep("Close Layout",
                              undo: { $0.putWorkspace(tiling, named: name, opening: false) },
                              redo: { $0.dropWorkspace(named: name) })
    }

    /// A layout a close took with it, back: the close toast's Undo and Keep.
    func putBackWorkspace(_ tiling: CanvasViewState.Tiling, named name: String) {
        guard let url = canvasSource().url, !CanvasWorkspaces.exists(name, of: url) else { return }
        putWorkspace(tiling, named: name, opening: false)
    }

    /// The delete itself: the workspace and its chips gone, with no question and no undo step.
    private func dropWorkspace(named name: String) {
        guard let url = canvasSource().url else { return }
        CanvasWorkspaces.remove(name, for: url)
        let doomed = tabs.tabs.filter { $0.view == .board(.workspace(name)) }.map(\.id)
        tabs.drop { $0.view == .board(.workspace(name)) }
        // After the switch, not before: the pane being torn down may be the one on screen, and a
        // window with nothing in it for one turn of the run loop flickers.
        applySelectedTab()
        for id in doomed { contentPane.drop(tab: id) }
        refreshTabModel()
    }

    /// A workspace saved under `name`, and its chip opened when `opening`.
    private func putWorkspace(_ tiling: CanvasViewState.Tiling, named name: String, opening: Bool) {
        guard let url = canvasSource().url else { return }
        CanvasWorkspaces.save(tiling, as: name, for: url)
        if opening { openTab(.board(.workspace(name))) }
        refreshTabModel()
    }

    /// One undoable workspace edit: `undo` on ⌘Z, `redo` on ⇧⌘Z, each registering the other.
    private func registerWorkspaceStep(_ name: String, undo: @escaping (ProjectSplitViewController) -> Void,
                                       redo: @escaping (ProjectSplitViewController) -> Void) {
        guard let manager = workspaceUndo else { return }
        manager.registerUndo(withTarget: self) { split in
            MainActor.assumeIsolated {
                undo(split)
                split.registerWorkspaceStep(name, undo: redo, redo: undo)
            }
        }
        manager.setActionName(name)
    }

    /// Where workspace edits are undone: the board's stack, which is where ⌘Z goes in a canvas window,
    /// whichever tab is up. The window's own when there is no board.
    private var workspaceUndo: UndoManager? { canvasPane?.store.undoManager ?? view.window?.undoManager }

    /// Back to the notes — View ▸ Show Canvas turning itself off. A tab of its own rather than a
    /// replacement: the canvas tab cannot become something else, and the notes already have a chip if
    /// they are open at all.
    func showTasks() { openTab(.notes) }

    /// Show the project's board, which is the canvas tab every window has.
    func showCanvas() { goToCanvas() }

    /// The project's board has appeared (or moved) since a tab was built. Rebuild the tab that is
    /// waiting on it, so a canvas that has just been made lands on screen rather than leaving the
    /// window on the pane that was holding still for it.
    /// The project's colour or texture changed, arrived with its first read, or is being tried in Project
    /// Settings: every mounted board takes it.
    func projectColorChanged() {
        let appearance = self.appearance
        for case let pane as CanvasPaneController in contentPane.allContent {
            pane.projectColor = appearance.color
            pane.projectTexture = appearance.texture
        }
    }

    /// What the boards draw: Project Settings' unsaved choice while there is one (see
    /// `ProjectAppearancePreview`), and otherwise what the store read. A saved choice is let go here,
    /// once the store says the same thing.
    private var appearance: ProjectAppearancePreview.Appearance {
        // A space's window wears the space's colour, as a project's wears the project's.
        let spaceColor = Spaces.shared.space(forCanvas: canvasSource().url).flatMap { ProjectColor(value: $0.color) }
        let saved = ProjectAppearancePreview.Appearance(
            color: spaceColor ?? store.color,
            texture: CanvasTexture.spec(for: store.texture, style: store.textureStyle, notesPath: store.notesPath,
                                        owner: self, whenReady: { [weak self] in self?.projectColorChanged() }))
        guard let name = store.projectName, let preview = ProjectAppearancePreview.shared.byProject[name] else {
            return saved
        }
        if preview.isCommitted, preview.color == saved.color, preview.texture == saved.texture {
            // After this pass rather than inside it: letting go changes what's being observed.
            DispatchQueue.main.async { ProjectAppearancePreview.shared.settled(for: name) }
            return saved
        }
        return preview
    }

    func canvasPathChanged() {
        syncFrame()
        canvasUnavailable = false
        triedReplacingCanvas = false
        // A board that has just appeared is the first chance to put the notes in their workspace —
        // which is how a new project's window opens on Notes rather than on a notes tab.
        let adopted = adoptNotesTab()
        let wantsBoard = tabs.selected.view.isBoard || tabs.selected.view == .notes
        if wantsBoard, !(contentPane.current is CanvasPaneController) {
            contentPane.drop(tab: tabs.selectedID)
        } else if !adopted {
            return
        }
        applySelectedTab()
    }

    /// Told when the column changes what it is showing, so the window can re-apply its width cap and
    /// its menus can re-validate.
    var onRendererChanged: (() -> Void)?

    /// The board's undo stack while one is showing, so ⌘Z in this window reaches the board rather than
    /// the task list — and, because the store is shared, undoes in the canvas's own window too.
    ///
    /// Asked of the pane rather than of its store, because a card you are typing in answers first: an
    /// open editor's ⌘Z is its own typing, not the document's. See `CanvasPaneController`.
    var undoManagerForContent: UndoManager? { canvasPane?.undoManagerForContent }

    // MARK: Retargeting

    /// Point this window at a different project. The store is swapped rather than rebound: stores are
    /// shared per project (see `StoreRegistry`), so rebinding one would quietly change the project for
    /// every other holder of it.
    func retarget(to newStore: PMStore, projectKey: String?) {
        guard newStore !== store else { return }
        store = newStore
        // A window taking a project is a project's window, whatever file it was opened on: the frame
        // over the new project's board, or the project list while that board is still being found.
        syncFrame()
        if spaceFrame == nil { sidebarHosting.rootView = AnyView(ProjectSidebar(store: newStore, state: state)) }
        // A switch is a change of place, and a short fade says so: cut straight across, one project's
        // card replacing another's in the same frame read as the card flickering, not as going
        // somewhere. Short enough that walking the sidebar with the arrow keys never waits on it.
        let fade = Motion.duration(0.15)
        if fade > 0, let layer = contentPane.view.layer {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = fade
            transition.timingFunction = Motion.Curve.out
            layer.add(transition, forKey: "projectSwitch")
        }
        // Every tab was a view of the *old* project, so none of them survive. The window follows this
        // with the new project's own remembered tabs; rebuilding here as well is what keeps the column
        // from being empty for the turn of the run loop in between.
        // Satellites stay out across the switch: a board with any out is kept for them rather than torn
        // down. See `CanvasSatelliteKeeper`.
        CanvasSatelliteKeeper.keepingSatellitesOut { contentPane.dropAll() }
        applySelectedTab()
        // The sidebar's selection *is* the window's project (see `ProjectSidebar`), so a switch moves
        // it — including a switch that came from somewhere else entirely, like Open Recent. Written
        // after the sidebar has been rebound to the new store, so the change is read against the
        // project the window is now on rather than the one it was on a line ago.
        // The key rather than `newStore.projectKey`: a store created for this switch doesn't know its
        // own project until its first (asynchronous) read lands.
        state.projectSelection = projectKey.map { [$0] } ?? []
    }

    // MARK: Sidebar

    var isSidebarCollapsed: Bool { sidebarItem.isCollapsed }

    /// Show/hide *this window's* sidebar. The View menu's ⌥⌘S and the header's toggle both land here.
    ///
    /// Sidebar visibility is per window, like every other source-list app: hiding it in one window
    /// doesn't reach into the others. The persisted value is only the default a first window opens
    /// with, so the app comes back the way you left it.
    override func toggleSidebar(_ sender: Any?) {
        // A space's sidebar is a plain pane, which the controller's own toggle leaves alone.
        if spaceFrame != nil { return toggleSpaceSidebar() }
        // An explicit toggle outranks the auto-hide in both directions: showing it means the window
        // makes room, and hiding it means it stays hidden however wide the window gets.
        sidebarHiddenForWidth = false
        if sidebarItem.isCollapsed { makeRoomForSidebar() }

        // Hidden some way other than this toggle, so it can't animate back — see `collapsedByToggle`.
        // No `sidebarAnimating` either: there is no slide for the sidebar to pin its layout through.
        if sidebarItem.isCollapsed, !collapsedByToggle {
            sidebarItem.isCollapsed = false
            splitView.layoutSubtreeIfNeeded()
            recordSidebarWidth()
            UserDefaults.standard.set(true, forKey: ProjectWindow.sidebarDefaultsKey)
            return
        }

        // Set before the animation starts, cleared once it's over: the sidebar only pins its layout and
        // clips while it's actually moving (see `ProjectSidebar`). The width it pins *to* is read here,
        // while the pane is still at rest — a collapsed item keeps its last width, so this is the width
        // the sidebar has now or is about to have again, in both directions.
        state.sidebarRestingWidth = sidebarWidthAtRest
        state.sidebarAnimating = true

        // Cleared by the animation's own completion, not by a timer set to outlast it. This used to be
        // a 0.4s `DispatchWorkItem` guessing at a ~0.25s slide, which is only ever right by margin: the
        // duration isn't ours to know, and under Reduce Motion, low power or load the unfreeze could
        // land mid-slide — causing exactly the reflow the freeze exists to prevent.
        //
        // `super.toggleSidebar` animates through the item's animator proxy, so running it inside an
        // animation group makes it this group's animation and the completion handler fires when it
        // actually ends. Re-entrancy is safe: a second toggle mid-flight starts its own group, and the
        // first group's completion sets the flag the second one has already re-raised, so the token
        // check keeps the stale completion from clearing it early.
        collapsedByToggle = !sidebarItem.isCollapsed
        settleToken &+= 1
        let token = settleToken
        NSAnimationContext.runAnimationGroup { _ in
            super.toggleSidebar(sender)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.settleToken == token else { return }
                self.state.sidebarAnimating = false
                // A window that opened with the sidebar hidden has never seen the restored width, so
                // the first time the pane appears is the first chance to learn it.
                self.recordSidebarWidth()
            }
        }
        // `toggleSidebar` animates, so `isCollapsed` is already the new value but the animation is in
        // flight; the observation has already mirrored it into the state and updated the scan. All
        // that's left here is persisting the preference — and only from here, because this is the one
        // path that means "the user asked for the sidebar to be like this from now on". A restore or a
        // divider drag changes the pane without changing what the next window should open with.
        UserDefaults.standard.set(!sidebarItem.isCollapsed, forKey: ProjectWindow.sidebarDefaultsKey)
    }

    /// Tick View ▸ Show Projects while the sidebar is showing.
    ///
    /// `toggleSidebar:` targets nil, so it walks the responder chain to here rather than to the app
    /// delegate — which means this is the only place that can answer for it. Without this the item sat
    /// permanently unchecked beside two neighbours (Show Focus Panel, Show Notes) that both check
    /// themselves in `AppDelegate.validateMenuItem`, so a window with its sidebar open showed a View
    /// menu offering to show it.
    ///
    /// A checkmark rather than a Show/Hide title swap, matching those two neighbours: three items in
    /// one group should say what they are the same way.
    ///
    /// Not an `override`: `NSSplitViewController` implements this in Objective-C but doesn't surface it
    /// to Swift, so there's nothing to override and nothing to call `super` on. Validation is only ever
    /// asked of the object that would *receive* the action, and the only action this controller answers
    /// is `toggleSidebar:` — so everything else that reaches here is already enabled by virtue of
    /// having got here.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleSidebar(_:)) {
            item.state = sidebarItem.isCollapsed ? .off : .on
        }
        return true
    }

    /// Hold the shared project scan open exactly while this window's sidebar is showing.
    private func syncProjectScan() {
        let wanted = !sidebarItem.isCollapsed
        guard wanted != holdsProjectScan else { return }
        holdsProjectScan = wanted
        if wanted { ProjectIndex.shared.retain() } else { ProjectIndex.shared.release() }
    }

    /// Release the scan retain when the window closes; the split view controller outlives its window
    /// only briefly, but the retain has to be balanced either way.
    func prepareForClose() {
        endSpaceFrame()
        // Before the release, so a collapse on the way down can't hand the retain straight back.
        collapseObservation?.invalidate()
        collapseObservation = nil
        resizeObservation.map(NotificationCenter.default.removeObserver)
        resizeObservation = nil
        // A board showing here holds the canvas document open, and the last holder is what saves it and
        // stops it polling the file. A window closing on a board must give that hold back — for every
        // tab that has one, not only the one on screen. Satellites stay out, as across a project
        // switch: a board with any out is kept for them (`CanvasSatelliteKeeper`).
        CanvasSatelliteKeeper.keepingSatellitesOut { contentPane.dropAll() }
        if holdsProjectScan {
            holdsProjectScan = false
            ProjectIndex.shared.release()
        }
    }
}

/// The project window's split view, which can draw its divider as nothing — a space's window, where
/// the sidebar and the content are one ground (docs/spaces.md § The frame).
final class ProjectSplitView: NSSplitView {
    var hidesDivider = false { didSet { needsDisplay = true; adjustSubviews(); hideDividerViews() } }
    override var dividerColor: NSColor { hidesDivider ? .clear : super.dividerColor }
    /// No width at all when hidden: a 1pt divider that draws nothing shows the window's plain
    /// background between two washes, which reads as a line. Nothing to grab either — the tiles'
    /// leading gutter is the sidebar's edge (`SidebarEdgeHandle`), which is what makes a divider
    /// unnecessary.
    override var dividerThickness: CGFloat { hidesDivider ? 0 : super.dividerThickness }

    /// **And no divider view.** At no thickness AppKit still keeps its `NSSplitDividerView`, 4pt wide
    /// across the seam, and the window server draws a 1pt light line at its leading edge — 2pt into
    /// the sidebar, plain beside a tile's 6pt gutter (2026-11-27). Nothing in the view tree paints it:
    /// `cacheDisplay` and `layer.render` both show the seam clean, the screenshot shows the line at
    /// the divider view's edge. So the view goes, and is kept gone through AppKit's own layouts.
    override func layout() {
        super.layout()
        hideDividerViews()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        hideDividerViews()
    }

    private func hideDividerViews() {
        for view in subviews where "\(type(of: view))" == "NSSplitDividerView" {
            if view.isHidden != hidesDivider { view.isHidden = hidesDivider }
        }
    }
}

/// The floating sidebar's frame: rounded, lifted off the content, and told when the pointer leaves it.
@MainActor
final class SidebarPeek: NSView {
    var onExit: () -> Void = {}
    private(set) var isPointerInside = false

    init(content: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        shadow = {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 18
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            return shadow
        }()
        content.wantsLayer = true
        content.layer?.cornerRadius = 12
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        subviews.first?.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { isPointerInside = true }
    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        // A moment's grace: a pointer that slips off the edge and straight back keeps it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !isPointerInside else { return }
            onExit()
        }
    }
}

// MARK: Bench

extension ProjectSplitViewController {
    /// Fold the sidebar away or bring it back without animating, for `CrossingBench.runJourney`'s
    /// `sidebarOff` — a measurement, not a gesture, so it must not leave an animation running into
    /// the first step.
    /// Swap the sidebar host's `.minSize` sizing off and back, for `CrossingBench`'s sidebar journey.
    func setSidebarSizingForBench(minSize: Bool) {
        sidebarHosting.sizingOptions = minSize ? [.minSize] : []
    }

    func setSidebarCollapsedForBench(_ collapsed: Bool) {
        guard let item = splitViewItems.first, item.isCollapsed != collapsed else { return }
        // motion: none — a measurement switching state between steps, not an animation anyone sees.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            item.isCollapsed = collapsed
        }
    }
}
