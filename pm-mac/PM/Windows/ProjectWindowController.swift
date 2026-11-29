import AppKit
import Combine
import PmLib
import SwiftUI

/// One project window: a real Mac window with a hidden titlebar and a full-size content view. The
/// traffic lights float over the sidebar, the content runs to the top of the frame, and the title is
/// still set (invisible) so window tabs, the Window menu and ⌘` all name the project properly.
///
/// This used to have a second chrome — the app's original borderless HUD, offered as a window-style
/// setting. That chrome now belongs to the focus panel, which is the surface it was always describing,
/// so a project window is unconditionally a window.
@MainActor
final class ProjectWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    /// The project this window shows. Changing it is `retarget(to:)`, not a write.
    private(set) var projectKey: String?
    private(set) var store: PMStore

    /// The board this window was opened *on*, when it was opened on a file rather than a project.
    ///
    /// A `.canvas` is a file and can live anywhere in the vault — several in a real one sit at its root
    /// belonging to no project at all — so "open this canvas" is an errand no project answers. It used
    /// to be answered by a second window type (`CanvasWindowController`), which is a whole idea of what
    /// a window is, kept for one case. This is the same case answered by the window the app already
    /// has: a project window with no project, showing that board.
    ///
    /// Only the *source* differs, which is why one optional is the whole of it — everything downstream
    /// of `canvasSource` is asking "which file", not "which project". And it is where the window
    /// **started**, not what it is: click a project in the sidebar and this clears, because a window
    /// showing a project's board should show *that project's* board. See `retarget`.
    private(set) var openedCanvas: URL?

    /// Which way this window is rendering its project — its task list, or its board.
    ///
    /// **Per project, and remembered.** A window opened onto a project, and a window retargeted at one,
    /// both come up the way that project was last looked at — see `ProjectRendererMemory`, which holds
    /// the argument and what it costs.
    private var renderer: ProjectRenderer = .tasks

    /// Set while a remembered canvas is waiting for its path.
    ///
    /// A project's canvas path arrives with the store's first read of its folder, so at the moment a
    /// window is built every project looks like a project without a board. Answering then would put
    /// the "no canvas yet" empty state on screen and take it away again a moment later, offering to
    /// make a canvas the project already has. The board tab shows an empty pane for that moment
    /// instead — see `ProjectSplitViewController.setTabs` — and `watchCanvasPath` finishes the job
    /// when the path lands.
    private var awaitsRememberedCanvas = false

    /// The project's canvas path arrives with the store's first read, and again whenever the project's
    /// folder is re-scanned. A window in canvas mode has to follow it: the path is nil for the moment
    /// after a retarget, so acting only at the moment of the switch would leave the window showing the
    /// previous project's board, or an empty state for a project that has one.
    private var canvasPathWatch: ObservationRelay?
    private var colorWatch: ObservationRelay?
    /// The last answer acted on — `removeDuplicates` in the shape the relay replaces.
    private struct CanvasAnswer: Equatable { let path: String?; let resolved: Bool }
    private var lastCanvasAnswer: CanvasAnswer?

    let state = ProjectWindowState()
    /// While focus mode is on: whether the sidebar was already folded when it came on, which is what
    /// leaving puts back. Nil when it's off. See `toggleFocusMode`.
    var focusSidebarWasCollapsed: Bool?
    /// The pane focus mode was entered in, which is the one to tell when it ends.
    weak var focusedPane: CanvasPaneController?
    private let split: ProjectSplitViewController

    /// The board showing in this window's content, if a board is what it is showing.
    var canvasPane: CanvasPaneController? { split.canvasPane }

    /// Called when the window has closed, so `WindowManager` can drop it.
    var onClose: ((ProjectWindowController) -> Void)?
    /// Asks to open a project — in this window or a new one. Supplied by `WindowManager`.
    var onOpenProject: ((String, Bool) -> Void)?

    init(projectKey: String?, store: PMStore, startsWithSidebar: Bool, remembersFrame: Bool,
         canvas: URL? = nil) {
        self.projectKey = projectKey
        self.store = store
        self.openedCanvas = canvas

        split = ProjectSplitViewController(store: store, state: state,
                                           startsWithSidebar: startsWithSidebar)

        let window = TextFocusWindow(
            contentRect: NSRect(x: 0, y: 0,
                                width: ProjectWindow.minContentWidth + ProjectWindow.sidebarWidth
                                    + ProjectWindow.sidebarDividerWidth,
                                height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        // Things' chrome: no toolbar, no visible title, content running under the titlebar. The title
        // is still *set* below — `titleVisibility` only hides it from the titlebar, while tabs, the
        // Window menu and ⌘` all keep reading it.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = NSSize(width: ProjectWindow.minContentWidth,
                                       height: ProjectWindow.minWindowHeight)
        // **No ceiling, and full screen is allowed.** There used to be both, and both were arguments
        // about a task list: one gains from every extra row it can show and nothing from being
        // stretched sideways, so the window stopped widening at 1120pt and the green button reverted
        // to plain zoom. Every tab is a board now — the notes are the project's card tiled alone — and
        // a board is a plane where every point of width is more of it you can see.
        //
        // The cap did not merely stop being useful, it started doing harm: it was re-applied whenever
        // a tab changed what it was showing, so zooming out of the notes pulled the window in under
        // your hands. Resizing somebody's window is a thing to do when they ask, and leaving the tiled
        // view is not asking.
        // **No native window tabs.** A project window has tabs of its own now — the notes, the board,
        // a frame on it, an arrangement of it — and AppKit's would sit in a bar directly above them
        // meaning something else entirely: another *project* beside this one. Two tab bars in one
        // window, one nested in the other, each with its own idea of what a tab is. Opening a second
        // project is still File ▸ New Window and the sidebar, which is what it always was.
        window.tabbingMode = .disallowed
        // An empty toolbar, purely for its geometry. A window with one gets the taller unified titlebar
        // and the lower, further-inset traffic lights that go with it — the proportions every current
        // Mac app has. Without a toolbar you get the compact titlebar, with the buttons tucked hard
        // into the corner.
        //
        // It has no delegate and therefore no items, `titlebarAppearsTransparent` keeps it from drawing
        // a background, and the split items' `titlebarSeparatorStyle = .none` keeps it from drawing a
        // line. So it costs nothing visually and is not a toolbar in the UI sense.
        //
        // A titlebar accessory is the obvious-looking alternative and doesn't work: an accessory with
        // `layoutAttribute = .top` adds a strip *below* the titlebar (Safari's bookmarks bar) without
        // making the titlebar itself taller or moving the window buttons. The unified toolbar is the
        // supported route to these metrics, so this is the intended API rather than a trick — the only
        // oddity is having no items in it. Nothing exposes it to the user: customization is off and the
        // app's hand-built menus offer no Show/Hide Toolbar, so it can't be toggled out from under the
        // header. And if it ever were, `measureTitlebarButtons` re-runs on the resize and the header
        // follows the new geometry rather than holding the old one.
        let toolbar = NSToolbar(identifier: "PMProjectTitlebar")
        toolbar.allowsUserCustomization = false
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        super.init(window: window)

        window.contentViewController = split
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.identifier = NSUserInterfaceItemIdentifier(ProjectWindow.windowIdentifier)

        // Wire the content's callbacks now that `self` exists.
        state.openProject = { [weak self] key, inNewWindow in
            self?.onOpenProject?(key, inNewWindow)
        }
        state.toggleSidebar = { [weak self] in self?.toggleSidebar() }
        state.tabs = split.tabModel
        // The split switches tabs on its own — a click on the bar — so it asks for the project's board
        // rather than being handed it. The store is the window's.
        //
        // `self.store` and `self.window` in full, and that is not a style choice: this closure is
        // written inside `init`, where the bare names `store` and `window` are the initialiser's own
        // parameter and local. Spelled that way the closure answers for the project the window was
        // *opened* on for the rest of its life, so retargeting to a project with no canvas and then
        // switching to the board handed back the previous project's file.
        split.canvasSource = { [weak self] in
            guard let self else { return (nil, nil) }
            // A window opened on a file shows that file. Ahead of the project's own board rather than
            // instead of it: the two never both apply, because opening on a file is what a window with
            // no project does, and taking a project clears it.
            return (self.openedCanvas ?? self.store.canvasPath.map { URL(fileURLWithPath: $0) },
                    self.windowName)
        }
        split.ensureCanvas = { [weak self] in self?.ensureProjectCanvas() }
        split.tabModel.openWorkspaceInNewWindow = { [weak self] name in self?.openWorkspaceInNewWindow(name) }
        split.tabModel.popOutWorkspace = { [weak self] name in self?.split.popOutWorkspace(name) }
        split.replaceCanvas = { [weak self] in self?.replaceUnreadableProjectCanvas() }
        watchCanvasPath()
        watchColor()
        split.syncFrame()
        split.onRendererChanged = { [weak self] in
            guard let self else { return }
            renderer = split.renderer
            ProjectTabMemory.remember(split.tabs, for: projectKey)
        }
        // One remembered frame for project windows, not one per project. A window is a window: it has
        // the size and place you last left it at, and pointing it at a different project doesn't move
        // or resize it. It used to autosave under `PMProject:<key>`, which meant every project carried
        // its own geometry — so the same window jumped and resized as you switched projects in it, and
        // each project's first window opened somewhere unrelated to where you were working.
        //
        // Only the window that opens with nothing else already up claims that frame. Later windows are
        // cascaded off it by `WindowManager` and deliberately don't write back, or every "Open in New
        // Window" would walk the remembered frame further down the screen.
        //
        // `setFrameAutosaveName` has to come after the window exists and before it's shown. Placement is
        // decided here rather than left to `NSWindowController`'s own cascade, which interacts with a
        // frame autosave name in ways that differ between the first window and later ones: centred by
        // default, the remembered frame instead when there is one, and `WindowManager` steps any
        // additional window off the one in front.
        shouldCascadeWindows = false
        window.center()
        if remembersFrame {
            window.setFrameAutosaveName("PMProject")
            window.setFrameUsingName("PMProject")
        }

        applyTitle()

        // Measure before the first frame is drawn, not after the window is ordered in. The defaults in
        // `ProjectWindowState` are only starting guesses — 92pt of traffic lights and a compact
        // titlebar's 13pt drop — so measuring in `show()` meant the header was laid out against the
        // guess and then visibly settled onto the real numbers as the window opened. `layoutIfNeeded`
        // forces the theme frame to place its buttons, which is what makes them measurable this early.
        window.layoutIfNeeded()
        measureTitlebarButtons()

        applyRememberedRenderer()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Open this window the way its project was last looked at.
    ///
    /// Called on the way up and again on every retarget, since a retarget is the same question asked
    /// about a different project.
    private func applyRememberedRenderer() {
        // A window opened on a file has one thing to show and no project whose habits to consult.
        // Nothing is pending either — the path did not have to be looked for, it was handed in.
        if openedCanvas != nil { return split.setTabs(ProjectTabSet(.board(.whole))) }
        // The tabs this project was last looked at through, seeded — for a project that has never had
        // any — from what the old one-renderer memory said. See `ProjectTabMemory`.
        let seed: ProjectTabView = ProjectRendererMemory.of(projectKey) == .canvas
            ? .board(.whole) : .notes
        var remembered = ProjectTabMemory.of(projectKey, seed: seed)
        // **The row is the project's workspaces**, in the order this window was left holding them, plus
        // any that have appeared since — a workspace you named is work you kept, and it should be along
        // the top when you come back. See `ProjectTabSet.include(workspaces:)`.
        //
        // **And the selection is left exactly where storage put it**, with one carry-over below for the
        // rows that predate the selection being able to answer. This used to ask a second store which
        // workspace you were last in and go there, on every open; overriding a stored selection that
        // way meant a project you had spent the evening in the notes of reopened in a workspace you had
        // deliberately left hours earlier (§7h).
        //
        // Only when the path is already known: a project whose board is still being looked for gets
        // this a moment later, from `watchCanvasPath`, which re-runs the whole of this.
        if let url = store.canvasPath.map({ URL(fileURLWithPath: $0) }) {
            remembered.include(workspaces: CanvasWorkspaces.names(of: url))
            // **A window closed before §7i knew which workspace it was in, and its tabs did not.** Back
            // then a board could be in "Main" while the tab holding it said `.whole`, so the selection
            // this row restores lands on the canvas and loses the thing you were working in. The board's
            // own memory is the only record of it; it is read once, cleared, and never written again —
            // see `CanvasViewMemory.takeWorkspaceName(of:)`.
            if let name = CanvasViewMemory.takeWorkspaceName(of: url),
               remembered.selected.view.isCanvas,
               let tab = remembered.first(showing: .board(.workspace(name))) {
                remembered.select(tab.id)
            }
        }
        // A board that isn't there yet is worth waiting for rather than falling back from: the store
        // learns the canvas path asynchronously, and answering in the meantime would either offer to
        // make a canvas the project already has or — as this did until the store could tell "nobody
        // has looked" from "there isn't one" — put the whole task list on screen for the fraction of a
        // second before the board arrived. The tabs are right either way; it is only the pane inside
        // the board tab that has to hold still. See `ProjectSplitViewController.setTabs`.
        // Every tab wants a board now, including the notes (§7d), and so does the workspace seeding
        // above — so what decides whether this has to be asked again is only whether the path is known.
        // A tab the window was opened *for* outranks the one it was last left on — see `askedFor`.
        if let askedFor {
            if let tab = remembered.first(showing: askedFor) { remembered.select(tab.id) }
            else { remembered.open(askedFor) }
        }
        let pending = !store.hasResolvedCanvasPath
        awaitsRememberedCanvas = pending
        if !pending { askedFor = nil }
        split.setTabs(remembered, canvasPending: pending)
    }

    /// The tab this window was opened to show, held until the remembered tabs have been applied for
    /// good.
    ///
    /// **A new window learns where its board is a moment after it is up**, and learning it re-applies
    /// the project's remembered tabs — which used to land Open in New Window on whatever tab the project
    /// was last left on, the canvas as often as not, a beat after it had shown the workspace you asked
    /// for.
    private var askedFor: ProjectTabView?

    /// Put `view` up, and keep it up through the remembered tabs arriving.
    func showTab(_ view: ProjectTabView) {
        askedFor = awaitsRememberedCanvas ? view : nil
        split.openTab(view)
    }

    /// ⌘Z goes to whatever this window is showing. With a board up that is the canvas document's own
    /// stack, shared with every other window showing the same file — which is the only coherent answer
    /// when they are all the same document.
    ///
    /// The task list gets one manager for the window, which is what AppKit would have made for it
    /// anyway: implementing this method at all takes the default away, so returning nil here would mean
    /// no undo in any text field in the window rather than "carry on as before".
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        if renderer == .canvas, let board = split.undoManagerForContent { return board }
        return windowUndoManager
    }

    private let windowUndoManager = UndoManager()

    // MARK: Presentation

    func show() {
        showWindow(nil)
        // Already measured in the initialiser; this catches a window restored to a frame (or a screen)
        // that changes the chrome between construction and appearing.
        measureTitlebarButtons()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// The space's frame, when this window is a space's.
    var spaceFrame: SpaceFrame? { split.spaceFrame }

    // MARK: The switcher (docs/spaces.md)

    /// The workspaces in this window's tab row, in row order.
    var workspaceTabNames: [String] { split.tabs.tabs.compactMap(\.view.workspaceName) }

    /// The canvas this window's workspaces are kept against.
    var workspaceCanvas: URL? { openedCanvas ?? store.canvasPath.map { URL(fileURLWithPath: $0) } }

    /// Show the window at its Notes, or at a workspace — and, given a card, with that tile picked.
    func show(workspace: String?, tile: String? = nil) {
        if let workspace {
            split.openTab(.board(.workspace(workspace)))
            if let tile, let pane = split.canvasPane {
                pane.whenInWorkspace(workspace) { [weak pane] in pane?.board.showTab(tile) }
            }
        } else {
            split.openTab(.notes)
        }
        show()
    }

    /// A window never shown, opened at launch only to bring a closed window's satellites back out and
    /// closed again once it has (`CanvasSatelliteKeeper.restoreKept`). Not remembered as open.
    var isCarrier = false

    /// Publish where the window's traffic lights actually sit, so the leftmost pane's header can start
    /// past them and sit level with them.
    ///
    /// Re-run on everything that can move them, not once on open. A window's chrome is not a constant:
    /// full screen takes the titlebar away entirely, joining a tab group adds a bar that moves the
    /// content area, and a resize can bring either about. Measured only in `show()`, a window that went
    /// full screen kept a titlebar-sized gap above a header with no titlebar over it, and the same
    /// stale-constant problem the measurement exists to avoid came back by another route.
    /// Write the window's own button geometry through to the view state, ignoring sub-point noise so a
    /// live resize doesn't republish (and re-lay-out the whole column) on every frame for a value that
    /// hasn't moved. The measuring itself is `NSWindow.titlebarButtonMetrics`.
    private func measureTitlebarButtons() {
        guard let metrics = window?.titlebarButtonMetrics() else { return }
        if abs(state.leadingTitlebarInset - metrics.leadingInset) > 0.5 {
            state.leadingTitlebarInset = metrics.leadingInset
        }
        if abs(state.titlebarButtonCenterY - metrics.buttonCenterY) > 0.5 {
            state.titlebarButtonCenterY = metrics.buttonCenterY
        }
    }

    // MARK: Retargeting

    /// Show a different project in this window. The store is swapped (stores are shared per project),
    /// the title follows, and the new project becomes the global focus since this window is the one in
    /// front. The window itself doesn't move: what it's showing changed, not which window it is.
    func retarget(to newStore: PMStore, projectKey newKey: String?) {
        guard newKey != projectKey else { return }
        projectKey = newKey
        store = newStore
        // The window has a project now, so it is a project's window: whatever file it was opened on is
        // where it started and not what it shows. Before `applyTitle` and the renderer, both of which
        // read it.
        openedCanvas = nil
        split.retarget(to: newStore, projectKey: newKey)
        applyTitle()
        pushFocusToDisk()
        // The new project decides how it is shown, not the window — and the board a canvas project
        // wants is the *new* one, whose path arrives with the new store's first read. So this can go
        // either way here and `watchCanvasPath` finishes it when the path lands.
        watchCanvasPath()
        watchColor()
        applyRememberedRenderer()
    }

    /// What this window is of: the file it was opened on, or the project. The header's pill says this.
    var windowName: String {
        // A space's window is named for the space (docs/spaces.md); any other file's, for the file.
        if let space = Spaces.shared.space(forCanvas: openedCanvas) { return space.title }
        if let openedCanvas { return openedCanvas.deletingPathExtension().lastPathComponent }
        let title = store.notes?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // The folder name is the fallback and the one that carries a code, so it's written the way the
        // rest of the app has been told to write names — see `ProjectCodes`.
        let name = (title?.isEmpty ?? true) ? store.projectName.map { ProjectCodes.display($0) } : title
        return name ?? "Folio"
    }

    /// The window's title — invisible in the titlebar, but what the Window menu, ⌘`, and the tab bar
    /// all show. The subtitle carries progress, which is where the header's "3/8" goes in a window.
    ///
    /// **The workspace in front goes on the end** — "S-004 Project Manager Tool — Dashboard" — because
    /// two windows on one project are otherwise two identical rows in the Window menu and ⌘`, and the
    /// workspace is what tells them apart. Workspaces only: the canvas is the project itself, and a
    /// frame or the notes tab is a place on it rather than a way of working. Kept current from
    /// `ProjectSplitViewController.refreshTabModel`, the funnel every switch and rename goes through.
    ///
    /// **The system's title only.** The header's pill names the board, and is `windowName` without the
    /// workspace — the workspace already has its chip beside it.
    /// This window as the satellite dock lists it — see `CanvasSatelliteDock.OpenProject`.
    var dockEntry: CanvasSatelliteDock.OpenProject {
        CanvasSatelliteDock.OpenProject(
            canvas: openedCanvas ?? store.canvasPath.map { URL(fileURLWithPath: $0) },
            title: windowName, color: store.color?.nsColor, icon: store.icon, window: window,
            show: { [weak self] in self?.show() },
            projectKey: openedCanvas == nil ? store.boundKey : nil, projectColor: store.color)
    }

    /// A space's colour changed (Space Settings, the dock mark's Colour): the boards' wash follows, as a
    /// project's does through `watchColor`.
    func spaceAppearanceChanged() {
        split.projectColorChanged()
    }

    func applyTitle() {
        CanvasSatelliteDock.shared.refresh()
        guard let window else { return }
        let workspace = split.tabs.selected.view.workspaceName.map { " \u{2014} \($0)" } ?? ""
        window.title = windowName + workspace
        // A window opened on a file carries it: `representedURL` is what gives the titlebar its proxy
        // icon and its ⌘-click path menu, which for a document window is most of what a title is for.
        if let openedCanvas {
            window.subtitle = ""
            window.representedURL = openedCanvas
            return
        }
        // A window retargeted away from the file it was opened on must lose the proxy icon with it: a
        // titlebar still offering the old canvas's path menu is a window claiming to be a document it
        // is not showing.
        window.representedURL = nil
        let p = store.progress
        window.subtitle = p.total > 0 ? "\(p.done) of \(p.total) done" : ""
    }

    /// This window's project, as its board — making the board first if the project hasn't got one.
    ///
    /// The canvas empty state's button and File ▸ Open Project Canvas in New Window are the same
    /// errand reached two ways, and the half worth not duplicating is the failure: creating the board
    /// writes a file, so a refusal has to be *said*. Silence and a window that didn't change is the one
    /// outcome that leaves you nothing to act on.
    ///
    /// Creation is a side effect of asking, which is `PMStore.openableCanvasPath`'s whole convention —
    /// a project is assumed to have a canvas, so opening one is never "make it, then open it".
    /// Make the project's board if it hasn't got one, without going to it — what a notes tab needs,
    /// since its notes are a card on that board (docs/canvas-workspaces.md §7d).
    ///
    /// **Quiet on both outcomes**, which is what separated it from the old `openProjectCanvas`. That one
    /// is a thing you asked for, so it says so when it cannot be done; this is the app making a file on
    /// its own behalf to answer a question you asked in other words, and the honest response to failing
    /// at it is to show you your notes the old way rather than to put up a box about a file you never
    /// mentioned.
    func ensureProjectCanvas() {
        guard !makingCanvas else { return }
        guard store.projectKey != nil else { return split.canvasCouldNotBeMade() }
        makingCanvas = true
        store.openableCanvasPath { [weak self] result in
            guard let self else { return }
            makingCanvas = false
            // On success the path publishes, and the watch above rebuilds the tab onto the board —
            // turning the notes tab into the Notes workspace on the way (`canvasPathChanged`, §7j).
            switch result {
            case .success:
                break
            case .failure:
                split.canvasCouldNotBeMade()
            }
        }
    }

    private var makingCanvas = false

    /// This project's canvas is there and will not open. Put a readable one in its place, and say where
    /// the old file went so the pane can offer it.
    ///
    /// **Only a project's own board.** A window opened on a `.canvas` file is looking at somebody's
    /// document, and rewriting one of those because it failed to parse would be a great deal to do to a
    /// file you were only asked to look at — `WindowManager.open(canvas:)` reports those instead. The
    /// declaration that every project has a canvas is about projects.
    private func replaceUnreadableProjectCanvas() -> URL? {
        guard openedCanvas == nil, let path = store.canvasPath else { return nil }
        do {
            let kept = try replaceUnreadableCanvas(at: path, notesPath: store.notesPath)
            Log.write("canvas replaced: \(path) — old file kept at \(kept)")
            return URL(fileURLWithPath: kept)
        } catch {
            Log.write("canvas replace failed: \(path): \(error)")
            return nil
        }
    }

    /// A second window on what this one shows — the project, or the canvas file it was opened on — with
    /// one of its workspaces up. This window is left as it is. See `WorkspaceCommands.openInNewWindow`.
    func openWorkspaceInNewWindow(_ name: String) {
        let other = WindowManager.shared.open(projectKey: projectKey, reusingExistingWindow: false,
                                              canvas: openedCanvas)
        other.showTab(.board(.workspace(name)))
    }

    /// A window on a project — or on a canvas file, for a board with no project — with one of its
    /// workspaces up: the project's window if it has one, else a new one. For satellites whose board
    /// has lost its window (`CanvasSatelliteKeeper.reopen`).
    static func showWorkspace(_ name: String, projectKey: String?, canvas: URL) {
        let tab: ProjectTabView = name.isEmpty ? .board(.whole) : .board(.workspace(name))
        if let projectKey { return WindowManager.shared.open(projectKey: projectKey).showTab(tab) }
        WindowManager.shared.open(canvas: canvas) { $0.showTab(tab) }
    }

    // MARK: Rendering the project as a board

    /// View ▸ Filter Sidebar, ⌥⌘F: the sidebar's filter field (docs/spaces.md § Filtering the sidebar).
    @objc func filterSidebar(_ sender: Any?) {
        split.spaceFrame?.askForFilter()
    }

    /// The project's colour and texture into every board in the window — on the first read, which is
    /// when a new store learns them, and whenever Project Settings changes either.
    private func watchColor() {
        colorWatch = ObservationRelay(tracking: { [weak self] in
            _ = self?.store.color
            _ = self?.store.texture
            _ = self?.store.textureStyle
            // And Project Settings' unsaved choice for this project, which the window shows while it's made.
            if let name = self?.store.projectName { _ = ProjectAppearancePreview.shared.byProject[name] }
        }) { [weak self] in
            afterCurrentUpdate { [weak self] in self?.split.projectColorChanged() }
            CanvasSatelliteDock.shared.refresh()
        }
    }

    private func watchCanvasPath() {
        // Both halves of the answer: where the board is, and whether that has been looked for at all.
        // A project with no board publishes nil over nil, which is no change to see — so a window
        // watching only the path would wait on it for ever. See `PMStore.hasResolvedCanvasPath`.
        lastCanvasAnswer = CanvasAnswer(path: store.canvasPath, resolved: store.hasResolvedCanvasPath)
        canvasPathWatch = ObservationRelay(tracking: { [weak self] in
            guard let self else { return }
            _ = store.canvasPath
            _ = store.hasResolvedCanvasPath
        }) { [weak self] in
            guard let self else { return }
            // `removeDuplicates` in the shape this replaces: observation announces an assignment, not
            // a change of value, and a reload that re-writes the same path is not news here.
            let answer = CanvasAnswer(path: store.canvasPath, resolved: store.hasResolvedCanvasPath)
            guard answer != lastCanvasAnswer else { return }
            lastCanvasAnswer = answer
            // On the next turn: this can still land inside a SwiftUI update, and re-entering the split
            // view's child swap from there is a layout change during an update.
            afterCurrentUpdate { [weak self] in
                guard let self else { return }
                if renderer == .canvas || awaitsRememberedCanvas {
                    awaitsRememberedCanvas = false
                    applyRememberedRenderer()
                }
                // Unconditionally, unlike before: a *notes* tab wants the board too now (§7d), and
                // its renderer is `.tasks`. The split answers for whether it has anything to do.
                split.canvasPathChanged()
            }
        }
    }

    /// The renderer switch, as the two places that still call it mean it: go to the canvas, or go to
    /// the notes.
    ///
    /// It used to change what the tab you were in was *showing*, a tab being a slot. The canvas is not
    /// a slot any more — it is the row's fixed point (§7i) — so both halves are now a switch to a tab
    /// rather than an edit to one, which is also the plainer reading of what the caller wanted.
    func setRenderer(_ next: ProjectRenderer) {
        if next == .canvas { split.showCanvas() } else { split.showTasks() }
        renderer = split.renderer
        // What the split actually settled on, which is not always what was asked for: a project with
        // no canvas lands on the empty state, and both memories should record the ask rather than a
        // failure that would send the window straight back into it on every launch.
        ProjectRendererMemory.remember(split.renderer, for: projectKey)
        ProjectTabMemory.remember(split.tabs, for: projectKey)
    }

    /// `then` with this window's frame (its sidebar) once its board has loaded and the frame is up —
    /// a window just opened builds its board a turn or more later. After about a second with none
    /// (a project with no board yet), `otherwise`.
    func whenFramed(tries: Int = 20, otherwise: (() -> Void)? = nil, _ then: @escaping (SpaceFrame) -> Void) {
        if let frame = split.spaceFrame { return then(frame) }
        guard tries > 0 else {
            Log.write("window: no frame came up for \(projectKey ?? "a file")")
            return otherwise?() ?? ()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.whenFramed(tries: tries - 1, otherwise: otherwise, then)
        }
    }

    /// A workspace up for a page the quick bar carried in — see
    /// `ProjectSplitViewController.goToWorkspaceForIncomingPage`.
    func showWorkspaceForIncomingPage() {
        split.goToWorkspaceForIncomingPage()
        renderer = split.renderer
        ProjectRendererMemory.remember(split.renderer, for: projectKey)
        ProjectTabMemory.remember(split.tabs, for: projectKey)
    }

    // MARK: Tabs

    /// View ▸ New Tab. Another view of this project beside the one you are in — the notes if you
    /// are on a board, the board if you are on the notes, which is the tab you most likely wanted and
    /// the one you can change with the switch if it wasn't.
    @objc func newProjectTab(_ sender: Any?) {
        // ⌘T in a space: the address, for a new web card in Today.
        if let frame = split.spaceFrame { return frame.askForAddress() }
        split.openTab(renderer == .canvas ? .notes : .board(.whole))
    }

    /// ⌃⇥ ⌃⇧⇥, and ⇧⌘] ⇧⌘[: the next tab. In a space, the next card in the sidebar's order.
    @objc func selectNextProjectTab(_ sender: Any?) {
        if let frame = split.spaceFrame { return frame.cycleCards(by: 1) }
        split.cycleTabs(by: 1)
    }
    @objc func selectPreviousProjectTab(_ sender: Any?) {
        if let frame = split.spaceFrame { return frame.cycleCards(by: -1) }
        split.cycleTabs(by: -1)
    }

    /// ⌘1…⌘9. Go to a tab by position, with ⌘9 meaning the last one however many there are.
    ///
    /// **These keys were being held for exactly this and were not free.** Backlog 17 said settle the
    /// navigation grammar before spending one, and the grammar is settled: §7c decided that a tab is
    /// where an open workspace lives, so "go to workspace *n*" and "go to tab *n*" stopped being two
    /// claimants on one key and became one act. Meanwhile ⌘1 and ⌘2 had quietly been spent anyway — on
    /// View ▸ Incomplete/All, whose only reader left with the task column (§7f), so the reservation was
    /// being kept by two items that did nothing.
    ///
    /// ⌘9 is the last tab rather than the ninth, which is what every browser on this Mac does and the
    /// only sensible thing for a row §7g can make longer than nine.
    ///
    /// ⌃1…9 still goes to a frame, and the modifier is still what tells the two words apart: a frame is
    /// somewhere on the board, a workspace is a way of looking at it.
    @objc func selectProjectTabByIndex(_ sender: Any?) {
        guard let slot = (sender as? NSMenuItem)?.tag else { return }
        if let frame = split.spaceFrame { return _ = frame.showCard(at: slot) }
        split.selectTab(at: slot == 8 ? .max : slot)
    }

    /// ⇧⌘T for a tile closed in a project's layout: its window in front, the card back in the layout
    /// that's up. False with no window on that canvas.
    static func reopen(_ closed: CanvasHistory.Closed) -> Bool {
        let target = closed.canvas.standardizedFileURL
        let controllers = NSApp.orderedWindows.compactMap { $0.windowController as? ProjectWindowController }
        guard let controller = controllers.first(where: {
            $0.split.spaceFrame?.isSpace != true && $0.split.canvasSource().url?.standardizedFileURL == target
        }) else { return false }
        controller.window?.makeKeyAndOrderFront(nil)
        guard let board = controller.split.canvasPane?.board, board.store.url.standardizedFileURL == target
        else { return false }
        board.reopenClosed(closed)
        return true
    }

    /// ⇧⌘W. The window, when ⌘W has come to mean the tab in it — see `TextFocusWindow.performClose`.
    /// Not `window?.performClose`, which is the override this exists to get past.
    @objc func closeProjectWindow(_ sender: Any?) {
        (window as? TextFocusWindow)?.performCloseIgnoringTabs(sender)
    }

    /// Close the tab that is up, and say whether there was one to close.
    ///
    /// False at one tab, because the last tab never closes — closing it is closing the window, which is
    /// exactly what ⌘W falls through to. See `TextFocusWindow.performClose`.
    /// **⌘W means the smallest thing you are inside.**
    ///
    /// A tile in a layout of several closes. A tab with a Close — the notes, a frame — closes. Past
    /// that this answers false and ⌘W means what it means everywhere else on this Mac. A workspace used
    /// to step out to the canvas instead, which stopped 2026-11-29: a layout never drops you onto the
    /// board.
    ///
    /// - Returns: whether the key was spent here. False sends it on to `NSWindow.performClose`.
    func closeSelectedProjectTab() -> Bool {
        // ⌘W in a space: the card in front (unpinned, or off the board); the window when there's none.
        if let frame = split.spaceFrame { return frame.closeFront() }
        // In a layout, a space's or a project's: the focused tile out of it, as the grip's ✕. ⌘Z or
        // ⇧⌘T puts it back. A layout of one tile closes its tab if it has a Close, else the window.
        if let board = split.canvasPane?.board, board.isTiled, (board.tiling?.ids.count ?? 0) > 1,
           let id = board.focusedTile ?? board.tiling?.ids.first {
            board.closeTileRemembering(id, inSpace: nil)
            return true
        }
        let selected = split.tabs.selected
        if split.tabs.closable(selected) {
            split.tabModel.close(selected.id)
            return true
        }
        // Not the canvas: stepping out of a layout onto the board is what ⌘W used to do here, and it
        // was the zoom out you hadn't asked for (2026-11-29). Nothing smaller is left, so the window.
        return false
    }

    // MARK: Sidebar

    /// The header's toggle, routed through the split view so it animates and persists in one place.
    /// Show the project list and put the keyboard in it — File ▸ All Projects…, which is "browse
    /// everything" rather than "toggle a pane", so it only ever opens the sidebar.
    func revealProjectList() {
        // In a project's frame the list is under the project's name.
        if let frame = split.spaceFrame, !frame.isSpace { return frame.askForProjects() }
        if isSidebarCollapsedNow { split.toggleSidebar(nil) }
        state.requestFocusProjectList()
    }

    private var isSidebarCollapsedNow: Bool { !isSidebarVisible }

    func toggleSidebar() {
        split.toggleSidebar(nil)
    }

    var isSidebarVisible: Bool { !split.isSidebarCollapsed }

    // MARK: NSWindowDelegate

    func windowDidBecomeMain(_ notification: Notification) {
        Log.write("window \(WindowManager.name(self)) became main: \(projectKey ?? "no project")")
        pushFocusToDisk()
        if let spaceID = spaceFrame?.spaceID { Spaces.shared.lastUsed = spaceID }
        // Joining or leaving a tab group moves the content area without resizing the window, and there
        // is no delegate callback for it. Becoming main is the moment that always follows.
        measureTitlebarButtons()
    }

    /// The chrome-change hooks. All three land in the same place: whatever moved, re-ask the buttons
    /// where they are. The measurement is two coordinate conversions and `publishTitlebarMetrics`
    /// swallows sub-point changes, so running it on every frame of a live resize costs nothing.
    func windowDidResize(_ notification: Notification) {
        measureTitlebarButtons()
    }

    /// The empty toolbar is only there to put a window's traffic lights where the header expects them.
    /// Full screen has no traffic lights at rest, and the toolbar would only make the bar the system slides
    /// down 66pt tall rather than 32 — so it goes for the duration, and comes back before the window
    /// does, so the windowed titlebar is measured with it in place.
    func windowWillEnterFullScreen(_ notification: Notification) {
        window?.toolbar?.isVisible = false
        fullScreenFrom = window?.frameDescriptor
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        window?.toolbar?.isVisible = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        measureTitlebarButtons()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        measureTitlebarButtons()
        fullScreenFrom = nil
    }

    /// Where the window was before it went full screen — what it comes back to.
    private var fullScreenFrom: String?

    /// Where the window is, as `NSWindow.frameDescriptor`, for the next launch: the frame it comes back
    /// to from full screen, while it is there — the screen-sized frame is no size for a window.
    var windowedFrameDescriptor: String? {
        guard let window else { return nil }
        return window.styleMask.contains(.fullScreen) ? fullScreenFrom ?? window.frameDescriptor : window.frameDescriptor
    }

    func windowWillClose(_ notification: Notification) {
        // Its last picture, for the overview's tile while it's closed (a space's; a project's goes from the dock).
        if let window, !WindowManager.shared.quitting, let space = Spaces.shared.space(forCanvas: openedCanvas) {
            WindowSnapshot.remember(window, key: "space:\(space.id)")
        }
        split.prepareForClose()
        onClose?(self)
    }

    // MARK: Menu commands answered by this window

    /// File ▸ New Task, and the same errand asked of this window from somewhere with no responder
    /// chain to walk — the quick bar, the menubar, `pm` itself.
    ///
    /// These used to nudge a counter the task column watched. The column is gone and the board answers
    /// these itself when it is the one being asked (`CanvasBoardView+Commands`), so what is left here
    /// is the *window-shaped* version of the ask: not "the card I am standing in" but "this project",
    /// which is its own note card. See `CanvasPaneController.aimAtProjectCard`.
    @objc func newTask(_ sender: Any?) {
        aimAtProjectCard { $0.requestNewTask() }
    }

    /// File ▸ New Session — the content opens the current session's note, starting a session first
    /// when there isn't one to continue.
    @objc func newSession(_ sender: Any?) {
        aimAtProjectCard { $0.requestNewSession() }
    }

    /// File ▸ Start a New Session, New Session's ⌥ alternate: a new sitting even inside the idle window.
    @objc func startNewSession(_ sender: Any?) {
        aimAtProjectCard { $0.requestNewSession(forcingNew: true) }
    }

    /// File ▸ End Session…: leave a line for next time as the session's last prose, and optionally make
    /// it the focused task (docs/sessions-and-time.md C1). Sessions still end on their own; this only
    /// says where to pick up. A standard alert sheet with a field and a checkbox.
    @objc func endSession(_ sender: Any?) {
        guard let window, let index = store.todaySessionIndex, !store.willStartNewSession,
              let sessions = store.notes?.sessions, sessions.indices.contains(index) else { NSSound.beep(); return }
        let session = sessions[index]
        let alert = NSAlert()
        alert.messageText = "End this session?"
        let label = SessionLabel(parsing: session.label)
        alert.informativeText = [store.projectName, label.time, label.name.isEmpty ? nil : label.name]
            .compactMap { $0 }.joined(separator: " · ")
        alert.addButton(withTitle: "End Session")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(string: "")
        field.placeholderString = "Next time, start with…"
        let focus = NSButton(checkboxWithTitle: "Make it the focused task", target: nil, action: nil)
        focus.state = .on
        let stack = NSStackView(views: [field, focus])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: 52)
        field.widthAnchor.constraint(equalToConstant: 300).isActive = true
        alert.accessoryView = stack
        alert.window.initialFirstResponder = field

        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self,
                  let line = sessionNextLine(field.stringValue) else { return }
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let focusing = focus.state == .on
            self.store.appendSessionNote(line) { [weak self] in
                if focusing { self?.store.addTodo(text: text) }
            }
        }
    }

    /// Open the project's details form — the summary, problem, goals, approach and learnings, which
    /// were five separate Raycast forms and are one brief here.
    ///
    /// Deferred by a turn, unlike the two above, because the quick bar's `>details` may have opened
    /// this window a moment ago and the board it is aimed at is not on screen yet.
    func editDetails() {
        afterCurrentUpdate { [weak self] in self?.aimAtProjectCard { $0.requestEditDetails() } }
    }

    private func aimAtProjectCard(_ act: @escaping (CanvasProjectCardCommands) -> Void) {
        split.canvasPane?.aimAtProjectCard(act)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleFocusMode(_:)):
            item.title = focusSidebarWasCollapsed == nil ? "Enter Focus Mode" : "Leave Focus Mode"
            return canvasPane != nil
        case #selector(focusOnCard(_:)):
            item.state = canvasPane?.isFocusedOnCard == true ? .on : .off
            return canvasPane != nil
        case #selector(newTask(_:)), #selector(newSession(_:)), #selector(startNewSession(_:)):
            return store.projectName != nil
        case #selector(endSession(_:)):
            // Only a session that's going: there's nothing to end in a cold project.
            return store.projectName != nil && store.todaySessionIndex != nil && !store.willStartNewSession
        case #selector(filterSidebar(_:)):
            return split.spaceFrame != nil
        case #selector(newProjectTab(_:)):
            // A space has no project, and New Tab is its address field (docs/spaces.md).
            return store.projectName != nil || split.spaceFrame != nil
        case #selector(selectNextProjectTab(_:)), #selector(selectPreviousProjectTab(_:)):
            // Dim at one tab, where there is nothing to cycle between.
            if let frame = split.spaceFrame { return frame.cardsInOrder.count > 1 }
            return split.tabs.tabs.count > 1
        case #selector(closeProjectWindow(_:)):
            return true
        case #selector(selectProjectTabByIndex(_:)) where split.spaceFrame != nil:
            // In a space ⌘1…⌘9 are the sidebar's cards, as Arc's tabs.
            guard let entry = item as? NSMenuItem, let frame = split.spaceFrame else { return false }
            let cards = frame.cardsInOrder
            let index = entry.tag == 8 ? cards.count - 1 : entry.tag
            guard cards.indices.contains(index) else {
                entry.title = entry.tag == 8 ? "Last Tab" : "Tab \(entry.tag + 1)"
                return false
            }
            entry.title = cards[index].title
            entry.state = cards[index].front ? .on : .off
            return true
        case #selector(selectProjectTabByIndex(_:)):
            // Nine slots retitled on validation, exactly as Go to Frame does it — a menu bar is built
            // once and the row it names changes under it. ⌘9 is the last tab however long the row is,
            // and says so rather than repeating the name of whichever tab that currently is.
            guard let entry = item as? NSMenuItem else { return false }
            let names = split.tabModel.items
            let last = entry.tag == 8
            let index = last ? names.count - 1 : entry.tag
            guard names.count > 1, index >= 0, index < names.count else {
                entry.title = last ? "Last Tab" : "Tab \(entry.tag + 1)"
                entry.state = .off
                return false
            }
            entry.title = last ? "Last Tab" : names[index].name
            entry.state = names[index].id == split.tabModel.selectedID ? .on : .off
            return true
        default:
            return true
        }
    }

    /// The frontmost window owns the global focus, so the CLI, Raycast and the menubar all follow
    /// whichever project you're looking at.
    private func pushFocusToDisk() {
        guard let projectKey, projectKey != PMFiles.focusedProjectKey() else { return }
        PMStore.setGlobalFocus(key: projectKey) {
            // The watcher will see the write too, but that's debounced by up to a second; nudging the
            // menubar here makes the switch feel immediate.
            (NSApp.delegate as? AppDelegate)?.syncFocusedStore()
        }
    }
}

/// The project window itself: an `NSWindow` that lends its token fields an editor of their own.
///
/// It used to do a second job — report on every first-responder change whether a text editor held the
/// keyboard, so the content's SwiftUI key equivalents could stand aside for a field you were typing in.
/// A SwiftUI `.keyboardShortcut` is offered the keystroke before the main menu is, so the task column
/// could not rely on Edit ▸ Select All winning the race and had to be told to stand down.
///
/// Nothing in the window claims a key that way any more. The board answers ⌘A / ⌘C / ⌘V / ⌘⌫ from the
/// responder chain (`CanvasBoardView+Commands`), where a text view holding the keyboard is already
/// ahead of it in the chain — which is the rule the flag was imitating. See
/// docs/canvas-workspaces.md §7e.
final class TextFocusWindow: NSWindow {
    /// **⌘W closes the tab you are in; the window goes when that was the last one.**
    ///
    /// Which is what every Mac app with tabs does, and what this one did not: File ▸ Close is
    /// `performClose:`, answered by the window itself before anything of ours is asked, so ⌘W took a
    /// window of six workspaces with no question. View ▸ Close Tab existed and had no key at all, so
    /// there was no keystroke for the narrower act and a hazardous one for the wider.
    ///
    /// Here rather than on a second menu item with the same key equivalent: the main menu is searched
    /// in order, File comes before View, and its Close would have won every time. ⇧⌘W is the window,
    /// through `performCloseIgnoringTabs`.
    /// ⌘S in a space: the sidebar, as Arc's (⌃⌘S, View ▸ Show Sidebar, works everywhere).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "s",
           let controller = windowController as? ProjectWindowController, controller.spaceFrame != nil {
            controller.toggleSidebar()
            return true
        }
        // ⇧⌘C in a space: the page's address, as Arc's (elsewhere it's Canvas in New Window).
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "c",
           let frame = (windowController as? ProjectWindowController)?.spaceFrame, frame.copyFrontAddress() {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func performClose(_ sender: Any?) {
        guard let controller = windowController as? ProjectWindowController,
              controller.closeSelectedProjectTab()
        else { return super.performClose(sender) }
    }

    /// The window itself, whatever its tabs are doing — File ▸ Close Window, ⇧⌘W.
    func performCloseIgnoringTabs(_ sender: Any?) { super.performClose(sender) }

    /// The token-aware field editor, made on first use and then shared — one per window, which is what
    /// a field editor is.
    private lazy var tokenEditor = TokenFieldEditor()

    /// Lend the token fields an editor that can draw a pill, and everything else the standard one.
    ///
    /// A `[[…]]` behaves as one thing in these fields — the caret steps over it, backspace takes all of
    /// it — and until this existed it did that while looking like plain text with odd spacing in it.
    /// The shared editor could only be reached through its delegate, which carries the glyph half of
    /// `TokenLayoutManager` and not the drawing half; see `TokenFieldEditor`.
    ///
    /// Scoped to `TokenClickField` rather than given to every field in the window, because a window
    /// also holds the find bar and the details form, and none of those contain a token to draw.
    override func fieldEditor(_ createFlag: Bool, for client: Any?) -> NSText? {
        guard TokenFieldEditor.wants(client) else { return super.fieldEditor(createFlag, for: client) }
        return tokenEditor
    }
}

// MARK: - Focus mode

extension ProjectWindowController {
    /// ⌘. — take the window down to what's on screen: the sidebar folds, the header's controls and the
    /// window's buttons slide away, the tiles take the room. ⌘. again, or Escape, puts it all back.
    /// The pane does its half — see `CanvasPaneController.setFocus`.
    @objc func toggleFocusMode(_ sender: Any?) {
        if focusSidebarWasCollapsed != nil { leaveFocusMode() } else { enterFocusMode(card: false) }
    }

    /// ⌥⌘. — the same, with the one card filling the window. Inside focus mode, it switches between
    /// the card and everything that was on screen.
    @objc func focusOnCard(_ sender: Any?) {
        guard let pane = canvasPane else { return NSSound.beep() }
        if focusSidebarWasCollapsed != nil { return pane.setFocus(true, card: !pane.isFocusedOnCard) }
        enterFocusMode(card: true)
    }

    private func enterFocusMode(card: Bool) {
        guard let pane = canvasPane else { return NSSound.beep() }
        let sidebar = split.splitViewItems.first
        focusSidebarWasCollapsed = sidebar?.isCollapsed ?? true
        focusedPane = pane
        pane.onLeaveFocus = { [weak self] in self?.leaveFocusMode() }
        // The sidebar first: starting its fold holds the main thread for a moment, and the pane's
        // animations started before it would spend their first frames in that wait and then jump.
        if let sidebar, !sidebar.isCollapsed { setSidebar(sidebar, collapsed: true) }
        pane.setFocus(true, card: card)
        Log.write("focus mode: on\(card ? " (card)" : "")")
    }

    func leaveFocusMode() {
        guard let wasCollapsed = focusSidebarWasCollapsed else { return }
        focusSidebarWasCollapsed = nil
        // The sidebar first, for the same reason as on the way in.
        if let sidebar = split.splitViewItems.first, sidebar.isCollapsed != wasCollapsed {
            setSidebar(sidebar, collapsed: wasCollapsed)
        }
        focusedPane?.setFocus(false, card: false)
        focusedPane?.onLeaveFocus = nil
        focusedPane = nil
        Log.write("focus mode: off")
    }

    private func setSidebar(_ item: NSSplitViewItem, collapsed: Bool) {
        guard !Motion.isReduced else { item.isCollapsed = collapsed; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.Tempo.travel
            context.allowsImplicitAnimation = true
            item.animator().isCollapsed = collapsed
        }
    }
}
