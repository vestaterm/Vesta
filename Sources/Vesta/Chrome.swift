import AppKit

/// Window + chrome + collapsible workspaces sidebar.
/// Uniform surface everywhere; seamless slim titlebar that flows into content.
/// Matches the locked mockup: hairlines (white @0.07) do the separating, never
/// brightness steps. Near-gray mint accent for selection + glow.
@MainActor
final class VestaWindowController: NSWindowController {

    private var theme: Theme

    // one near-uniform surface tone — from ghostty `background` / `vesta-surface`
    private var surface: NSColor

    // hairline alphas straight from the mockup tokens
    private func hair(_ a: CGFloat = 0.07) -> NSColor { NSColor(white: 1, alpha: a) }

    // text tiers (oklch lightness → approx white alpha)
    private func txt(_ tier: Tier) -> NSColor {
        switch tier {
        case .full:  return NSColor(white: 0.93, alpha: 1)
        case .dim:   return NSColor(white: 0.66, alpha: 1)
        case .faint: return NSColor(white: 0.46, alpha: 1)
        }
    }
    private enum Tier { case full, dim, faint }

    // MARK: – action closures (wired by AppDelegate)
    // Every index is a FLAT workspace index (store.workspaces) or a group index
    // (store.groups) — there is no project layer above them any more.
    private let onSelectWorkspace:    (Int) -> Void
    private let onCloseWorkspace:     (Int, String?) -> Void   // (ws, paneID identity guard)
    private let onNewWorkspace:       () -> Void
    private let onToggleGroup:        (Int) -> Void
    private let onRenameWorkspace:    (Int, String?) -> Void
    private let onRenameGroup:        (Int, String) -> Void
    private let onSetWorkspaceColor:  (Int, NSColor?) -> Void
    private let onSetGroupColor:      (Int, NSColor?) -> Void
    private let onSetGroupDir:        (String, String?) -> Void   // by group id (async panel)
    private let onRemoveGroup:        (Int) -> Void
    private let onUngroup:            (Int) -> Void          // dissolve group, keep its workspaces
    private let onGroupFromWorkspace: (Int) -> Void
    private let onMoveToGroup:        (Int, String?) -> Void   // (ws, group id; nil ⇒ ungroup)
    private let onNewWorktree:        (Int, String, String?) -> Void  // (ws, branch, identity)
    private let onReorderTopLevel:    (Int, Int, String) -> Void       // (from-unit, dropGap, unit id)
    private let onReorderMember:      (Int, Int, Int, String) -> Void  // (group, from, dropGap, paneID)

    /// Lite window: no sidebar/footer ever (permanently collapsed), no sidebar toggle.
    let lite: Bool

    private var sidebar: NSView!
    private var sidebarWidth: NSLayoutConstraint!
    private var toggleButton: NSButton!
    private var sidebarOpen = true
    // Track the "open" width so ⌘B always restores to whatever drag set.
    private var openWidth: CGFloat

    private var footer: NSTextField!
    private var dirLabel: NSTextField!
    private weak var titlebarAccessory: NSView?   // host of toggle/folder/path/pill — hidden during onboarding
    private weak var bellAccessory: NSView?        // trailing host of the bell — hidden during onboarding
    private var bellButton: NSButton!
    private var bellDot: NSView!                  // unread indicator overlaid on the bell
    var onBell: (() -> Void)?                      // set by AppDelegate → opens the notifications panel

    // Prefix-mode "armed" indicator (shown in the titlebar while waiting for the
    // next key). Color comes from theme.accent — never hardcoded.
    private var prefixPill: NSTextField?

    // Mutable container for the sidebar rows — cleared+refilled by setSidebar.
    private var projectsStack: NSStackView!
    private var wsCount: NSTextField?        // WORKSPACES count, pinned in the header (not scrolled)
    private var projScroll: NSScrollView?    // wraps the row list; appearance tracks surface

    // Drag-to-reorder state. While a press or drag is live, setSidebar is suppressed (the
    // ~1Hz sidebar rebuild would otherwise destroy the row mid-interaction — even a plain
    // click resolves at mouseUp now, and a detached row isn't guaranteed its mouseUp).
    // Suppressed rebuilds stash into pendingItems and replay on release, so no refresh
    // is ever lost; lastItems lets a cancelled drag rebuild from truth immediately.
    private var suppressRebuild = false
    private var lastItems: [SidebarItem] = []
    private var pendingItems: [SidebarItem]?   // rebuild that arrived while suppressed
    private weak var dragRow: TaggedRow?
    private var dragGap = 0
    private var dragEscMonitor: Any?
    // Interactive drag: a bitmap snapshot of the grabbed row floats with the cursor while the
    // real row (alpha 0) HOLDS the gap in the stack; neighbour rows slide as the stack's own
    // arrangedSubview order is animated. See wireDrag/beginDrag for the full rationale.
    private var dragSnapshot: NSView?
    private var dragUnits: [[NSView]] = []   // lane rows grouped into reorder units (sessions: 1 row each; projects: divider + its sessions)
    private var dragUnitFrom = 0             // index of the grabbed unit within the lane
    private var dragRangeStart = 0           // arranged-subview index where the lane's units begin
    private var dragMidYs: [CGFloat] = []    // candidate midpoints (window y-up) FROZEN at begin — gap math never reads the sliding live frames
    private var dragOriginFrame: NSRect = .zero   // grabbed row's stack-coord frame at pickup (cancel target)
    private var dragGrabOffset: CGFloat = 0       // snapshot-origin − cursor at pickup, so the float doesn't jump
    private var dragLaneMinY: CGFloat = 0         // lane clamp (stack coords)
    private var dragLaneMaxY: CGFloat = 0
    // Last cursor position seen by moveDrag (WINDOW coords). mouseUp gives endDrag no point of
    // its own, and the drop-on-header test needs the cursor's FINAL spot — so we stash it.
    private var dragLastPoint: NSPoint = .zero
    private var dragSettling = false              // true while the drop/cancel settle animation runs
    // The in-flight settle's finalize, stored so it can be flushed SYNCHRONOUSLY (new drag
    // starting mid-settle, willClose) instead of waiting on the animation completion. Exactly
    // once: flushSettle nils it before invoking, so whichever path fires first wins.
    private var pendingFinalize: (() -> Void)?

    init(theme: Theme, content: NSView, lite: Bool = false,
         onSelectWorkspace: @escaping (Int) -> Void = { _ in },
         onCloseWorkspace:  @escaping (Int, String?) -> Void = { _, _ in },
         onNewWorkspace:    @escaping () -> Void    = {},
         onToggleGroup:     @escaping (Int) -> Void = { _ in },
         onRenameWorkspace:   @escaping (Int, String?) -> Void  = { _, _ in },
         onRenameGroup:       @escaping (Int, String) -> Void   = { _, _ in },
         onSetWorkspaceColor: @escaping (Int, NSColor?) -> Void = { _, _ in },
         onSetGroupColor:     @escaping (Int, NSColor?) -> Void = { _, _ in },
         onSetGroupDir:       @escaping (String, String?) -> Void = { _, _ in },
         onRemoveGroup:       @escaping (Int) -> Void           = { _ in },
         onUngroup:           @escaping (Int) -> Void           = { _ in },
         onGroupFromWorkspace: @escaping (Int) -> Void          = { _ in },
         onMoveToGroup:     @escaping (Int, String?) -> Void = { _, _ in },
         onNewWorktree:     @escaping (Int, String, String?) -> Void = { _, _, _ in },
         onReorderTopLevel: @escaping (Int, Int, String) -> Void      = { _, _, _ in },
         onReorderMember:   @escaping (Int, Int, Int, String) -> Void = { _, _, _, _ in }) {
        self.theme = theme
        self.surface = theme.background
        self.lite = lite
        // Restore the dragged sidebar width if saved, else the config default.
        let savedWidth = UserDefaults.standard.double(forKey: "VestaSidebarWidth")
        self.openWidth = savedWidth > 0 ? CGFloat(savedWidth) : CGFloat(VestaConfig.shared.sidebarWidth)
        // Restore collapsed/open state across launches (defaults to open).
        // Lite: permanently collapsed — the sidebar (and the footer inside it) never shows.
        self.sidebarOpen = lite ? false
            : UserDefaults.standard.object(forKey: "VestaSidebarOpen") as? Bool ?? true
        self.onSelectWorkspace = onSelectWorkspace
        self.onCloseWorkspace  = onCloseWorkspace
        self.onNewWorkspace    = onNewWorkspace
        self.onToggleGroup     = onToggleGroup
        self.onRenameWorkspace   = onRenameWorkspace
        self.onRenameGroup       = onRenameGroup
        self.onSetWorkspaceColor = onSetWorkspaceColor
        self.onSetGroupColor     = onSetGroupColor
        self.onSetGroupDir       = onSetGroupDir
        self.onRemoveGroup       = onRemoveGroup
        self.onUngroup           = onUngroup
        self.onGroupFromWorkspace = onGroupFromWorkspace
        self.onMoveToGroup     = onMoveToGroup
        self.onNewWorktree     = onNewWorktree
        self.onReorderTopLevel = onReorderTopLevel
        self.onReorderMember   = onReorderMember

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.titlebarSeparatorStyle = .none      // no hairline between titlebar and content
        // Translucency needs a non-opaque window from FIRST paint — applyTheme doesn't run
        // on the plain launch path, so this can't wait for it.
        win.isOpaque = !VestaConfig.shared.seeThrough
        win.backgroundColor = VestaConfig.shared.seeThrough ? .clear : surface
        win.isMovableByWindowBackground = false
        // Keep the window object alive when the user closes it, so the app can
        // re-show it (closing the window doesn't quit Vesta).
        win.isReleasedWhenClosed = false
        win.center()
        // Remember window size/position across launches (falls back to centered).
        win.setFrameAutosaveName("VestaMainWindow")
        win.collectionBehavior.insert(.fullScreenPrimary)

        super.init(window: win)

        buildContent(content: content)
        buildTitlebarAccessory()
        updateToggleTint()
        flattenTitlebarSoon()
        // AppKit re-shows the titlebar material on key/main changes — re-flatten then.
        for n: NSNotification.Name in [NSWindow.didBecomeKeyNotification,
                                       NSWindow.didBecomeMainNotification,
                                       NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: n, object: win, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flattenTitlebarSoon() }
            }
        }
        // Cursor blink follows window-key state: the focused pane blinks only while
        // the window is key (an inactive window shows a hollow, non-blinking cursor).
        // Only the first-responder terminal pane reacts; all other surfaces are
        // already unfocused. resignFirstResponder/becomeFirstResponder handle the
        // intra-window case; these two handle the window gaining/losing key.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: win, queue: .main) { [weak win] _ in
            MainActor.assumeIsolated { (win?.firstResponder as? TerminalPane)?.windowKeyChanged(true) }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: win, queue: .main) { [weak win] _ in
            MainActor.assumeIsolated { (win?.firstResponder as? TerminalPane)?.windowKeyChanged(false) }
        }
        // Window closing mid-drag: endDrag never runs from mouseUp, which would leak the
        // Esc key monitor and strand the drag state. Flush an in-flight settle FIRST (its
        // animation completion may never fire on a closing window — the stored finalize runs
        // the drop's original commit synchronously), then cancel a still-live drag (idempotent).
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushSettle()
                self?.endDrag(commit: false, animated: false)
            }
        }
    }

    private weak var titlebarBacking: NSView?

    /// A transparent titlebar still shows two seams over a very dark surface: AppKit's faint
    /// material/background view, and `_NSTitlebarDecorationView`'s bottom hairline at the
    /// titlebar/content boundary (visible over the terminal, hidden over the same-colour
    /// sidebar). Own an opaque backing pinned over the titlebar (sized via autoresizing —
    /// Auto Layout doesn't work inside NSTitlebarView, which positions children by frame; it
    /// collapsed to 0×0), extended a few px below to cover the boundary, and hide the
    /// background/decoration/separator views. The backing is click-through so dragging works,
    /// and the accessory + traffic lights are lifted back above it. ponytail: view grafts are
    /// the only durable handle AppKit gives for the titlebar.
    private var rootGlass: GlassView?   // glass mode's behind-window material (root-level)
    static let heatAmber = NSColor(srgbRed: 0.88, green: 0.70, blue: 0.47, alpha: 1)  // unseen-failure rail
    private var newWorkspaceBtn: NSButton?       // titlebar +, pinned to the sidebar edge
    private var plusLeading: NSLayoutConstraint?    // syncTitlebarLayout-driven
    private var titlebarBand: NSView?   // glass mode's full-width titlebar tint strip
    private var frozenShade: NSView?    // opaque strip shown while the terminal is frozen

    func flattenTitlebar() {
        window?.titlebarSeparatorStyle = .none
        // Glass mode: no opaque backing (the root material is the look), but the system's
        // own titlebar decorations must STILL be hidden — they paint a mismatched dark
        // strip over the terminal side (the "weird seam"). Fall through to hide(), skip
        // the backing install.
        let glass = VestaConfig.shared.glassSidebar
        guard let bar = window?.standardWindowButton(.closeButton)?.superview else { return }
        if glass {
            if let frame = window?.contentView?.superview {
                func hideDecor(_ v: NSView) {
                    if v is GlassView { return }
                    let n = "\(type(of: v))"
                    if v is NSVisualEffectView || n.contains("Separator")
                        || n.contains("Decoration") || n.contains("TitlebarBackground") {
                        v.isHidden = true
                    }
                    v.subviews.forEach(hideDecor)
                }
                frame.subviews.forEach(hideDecor)
            }
            titlebarBacking?.isHidden = true   // stale backing from a pre-toggle run
            return
        }
        titlebarBacking?.isHidden = false
        let backing = titlebarBacking ?? {
            let b = TitlebarBackingView()
            b.wantsLayer = true
            b.translatesAutoresizingMaskIntoConstraints = true
            b.autoresizingMask = [.width, .height]
            bar.addSubview(b)
            titlebarBacking = b
            return b
        }()
        backing.frame = bar.bounds.insetBy(dx: 0, dy: -6)   // cover the titlebar + the boundary seam
        backing.layer?.backgroundColor = surface.cgColor
        // Front so it covers the material wherever it sits; then lift the accessory + traffic
        // lights back above it so they stay visible and clickable.
        bar.addSubview(backing, positioned: .above, relativeTo: nil)
        // Lift each accessory's clip view (leading: toggle/folder/path; trailing: bell) back
        // above the backing so they stay visible — walk up from a known child to the bar.
        let anchors: [NSButton?] = [toggleButton, bellButton]
        for anchor in anchors {
            var node: NSView? = anchor
            while let n = node, n.superview !== bar { node = n.superview }
            if let accChild = node, accChild.superview === bar {
                bar.addSubview(accChild, positioned: .above, relativeTo: backing)
            }
        }
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let b = window?.standardWindowButton(type), b.superview === bar {
                bar.addSubview(b, positioned: .above, relativeTo: nil)
            }
        }
        // Belt-and-suspenders: hide the material/background and the decoration hairline.
        if let frame = window?.contentView?.superview {
            func hide(_ v: NSView) {
                if v is GlassView { return }   // OUR glass (overlays / glass mode) is never prey
                let n = "\(type(of: v))"
                if v !== backing,
                   v is NSVisualEffectView || n.contains("Separator")
                     || n.contains("Decoration") || n.contains("TitlebarBackground") {
                    v.isHidden = true
                }
                v.subviews.forEach(hide)
            }
            frame.subviews.forEach(hide)
        }
    }

    /// The titlebar's effect view is created lazily — on a cold first window it can appear
    /// *after* a single flatten pass runs (the material then shows until something re-themes
    /// the window, e.g. a new window). Retry on a short bounded schedule to catch it whenever
    /// AppKit builds it. ponytail: a few timed retries beat the lazy-init race; AppKit exposes
    /// no "titlebar ready" hook. Also re-run on reload / key-window changes (observers in init).
    func flattenTitlebarSoon() {
        for ms in [0, 80, 200, 500, 1000] {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                self?.flattenTitlebar()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("no xib") }

    // MARK: public updates

    /// Live config reload (no relaunch): adopt new colors. Sidebar rows rebuild
    /// with the new accent on the next setSidebar() (the caller's refresh()).
    func applyTheme(_ t: Theme) {
        theme = t
        surface = t.background
        lastItems = []   // invalidate the skip-if-unchanged cache — rows must repaint in the new theme
        let glass = VestaConfig.shared.glassSidebar
        window?.isOpaque = !VestaConfig.shared.seeThrough
        window?.backgroundColor = VestaConfig.shared.seeThrough ? .clear : surface
        // Live toggle is best-effort (full glass applies on relaunch): OFF hides the stale
        // material; ON can't retrofit a blur into an existing window, only re-tint.
        rootGlass?.isHidden = !glass
        titlebarBand?.isHidden = !glass
        titlebarBand?.layer?.backgroundColor = t.background.withAlphaComponent(VestaConfig.shared.terminalOpacity).cgColor
        frozenShade?.layer?.backgroundColor = t.background.cgColor
        sidebar?.layer?.backgroundColor = glass
            ? surface.withAlphaComponent(VestaConfig.shared.sidebarOpacity).cgColor : surface.cgColor
        if let projScroll { applyScrollAppearance(projScroll) }
        flattenTitlebarSoon()
        prefixPill?.textColor = t.accent
        prefixPill?.layer?.borderColor = t.accent.cgColor
        prefixPill?.layer?.backgroundColor = t.accent.withAlphaComponent(0.12).cgColor
        bellButton?.contentTintColor = txt(.faint)            // re-theme the bell + unread dot
        bellDot?.layer?.backgroundColor = t.accent.cgColor
    }

    // Footer = git/normal status, plus an optional plugin status (vesta.status) appended
    // so the two don't clobber each other.
    private var baseStatus = "▌ normal"
    private var luaStatus = ""
    func setStatus(_ text: String) { baseStatus = text; renderFooter() }
    func setLuaStatus(_ s: String) { luaStatus = s; renderFooter() }
    private func renderFooter() {
        let full = luaStatus.isEmpty ? baseStatus : "\(baseStatus) · \(luaStatus)"
        footer?.stringValue = full
        footer?.toolTip = full   // single-line footer truncates; the tooltip keeps it whole
    }
    func setDir(_ text: String) {
        dirLabel?.attributedStringValue = dirAttributed(text)
        // Custom titlebar hides the system title, but set it anyway so Mission
        // Control, the Window menu, and ⌘` show a meaningful label.
        window?.title = text
    }

    /// Show/hide the prefix-armed indicator (driven by PrefixState.onArmedChange).
    func setPrefixArmed(_ armed: Bool) { prefixPill?.isHidden = !armed }

    /// Rebuild the WORKSPACES area from the given snapshot.
    /// Single source of sidebar truth — called on every onChange.
    func setSidebar(_ items: [SidebarItem]) {
        guard !lite else { return }   // nothing to render; skip the row rebuild entirely
        guard let stack = projectsStack else { return }
        // A press/drag is live — keep the pressed row intact; stash the data and replay it
        // when the interaction releases (endPress / endDrag), so the refresh isn't lost.
        if suppressRebuild { pendingItems = items; return }
        // Nothing changed since the last render → keep the existing rows. This is what
        // makes the ~1Hz refresh free at idle (no view churn, no layout, no tracking-area
        // resets — hover state survives too). applyTheme clears the cache so a re-theme
        // with identical data still repaints.
        if items == lastItems, !stack.arrangedSubviews.isEmpty { return }
        lastItems = items

        // Remove all previously arranged subviews (avoid constraint leaks).
        let old = stack.arrangedSubviews
        old.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }

        // The WORKSPACES header is pinned outside the scroll view — just refresh its count
        // here. It counts WORKSPACES, not rows: a group contributes its members, never itself.
        let total = items.reduce(0) { n, item in
            switch item {
            case .workspace:      return n + 1
            case let .group(g):   return n + g.members.count
            }
        }
        wsCount?.stringValue = String(format: "%02d", total)

        if items.isEmpty {
            // Only reachable transiently — the pool always re-seeds a workspace.
            let empty = NSTextField(labelWithString: "no workspaces")
            empty.font = Fonts.mono(12)
            empty.textColor = txt(.faint)
            stack.addArrangedSubview(padded(empty, left: 20, right: 16))
        } else {
            // Every group in render order — the "Move to group ▸" submenu of each workspace
            // row is built from this (each row drops its OWN group before showing it).
            let groups: [(id: String, name: String)] = items.compactMap {
                guard case let .group(g) = $0 else { return nil }
                return (id: g.id, name: g.name)
            }
            for (i, item) in items.enumerated() {
                var last: NSView
                switch item {
                case let .workspace(w):
                    // Top-level workspace: full stack width, no group indent.
                    let row = makeWorkspaceRow(w, groups: groups)
                    stack.addArrangedSubview(row)
                    // Cards never touch the sidebar's right hairline — same 8pt inset member
                    // cards get (only group-header dividers run the full width).
                    row.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -8).isActive = true
                    last = row
                case let .group(g):
                    let header = makeGroupRow(g)
                    stack.addArrangedSubview(header)
                    // Headers run the full sidebar width — the count slot IS the right edge.
                    header.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
                    last = header
                    if !g.collapsed {
                        stack.setCustomSpacing(6, after: header)   // members clear the header's hairline
                        for m in g.members {
                            let row = makeWorkspaceRow(m, groupIdx: g.groupIndex,
                                                       groups: groups.filter { $0.id != g.id })
                            stack.addArrangedSubview(row)
                            row.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -8).isActive = true
                            last = row
                        }
                    }
                }
                // Breathing room between top-level items.
                if i < items.count - 1 { stack.setCustomSpacing(10, after: last) }
            }
        }
    }

    // MARK: build

    private func buildContent(content: NSView) {
        let root = NSView()
        root.wantsLayer = true
        // Glass mode: root paints nothing; a behind-window material at the very back gives
        // the sidebar AND the titlebar strip their blur (the terminal side is covered by the
        // workspace container's opaque background). Solid surface otherwise.
        root.layer?.backgroundColor = VestaConfig.shared.seeThrough
            ? NSColor.clear.cgColor : surface.cgColor
        if VestaConfig.shared.glassSidebar {
            let fx = GlassView()
            fx.material = .sidebar
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(fx)
            NSLayoutConstraint.activate([
                fx.topAnchor.constraint(equalTo: root.topAnchor),
                fx.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                fx.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                fx.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
            rootGlass = fx
            // Titlebar strip over the terminal: matches the TERMINAL column it caps
            // (surface color at the terminal's own opacity), so the band and the pane read
            // as one piece. Constrained to START at the sidebar's edge (below) — overlapping
            // the sidebar would double-tint it and re-create the seam.
            let band = NSView()
            band.wantsLayer = true
            band.translatesAutoresizingMaskIntoConstraints = false
            // theme.background = ghostty's `background` (the terminal's true color) — NOT the
            // chrome surface, which vesta-surface can override away from the terminal.
            band.layer?.backgroundColor = theme.background.withAlphaComponent(VestaConfig.shared.terminalOpacity).cgColor
            titlebarBand = band
        }

        sidebar = makeSidebar()
        content.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(sidebar)
        root.addSubview(content)
        if let band = titlebarBand {
            root.addSubview(band)
            NSLayoutConstraint.activate([
                band.topAnchor.constraint(equalTo: root.topAnchor),
                band.heightAnchor.constraint(equalToConstant: 34),
                band.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
                band.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        }
        // Frozen shade: the strip over the terminal when this window shows a FROZEN
        // snapshot (its workspace is live in another window). The snapshot paints an
        // OPAQUE theme background, but the glass band above it stays translucent — so the
        // titlebar kept the live wallpaper glow while the content dimmed. Opaque and above
        // the band, it makes the whole column read as one muted piece; the titlebar text
        // sits in accessory views (a layer above contentView) and stays legible.
        let shade = NSView()
        shade.wantsLayer = true
        shade.translatesAutoresizingMaskIntoConstraints = false
        shade.layer?.backgroundColor = theme.background.cgColor
        shade.isHidden = true
        root.addSubview(shade)
        NSLayoutConstraint.activate([
            shade.topAnchor.constraint(equalTo: root.topAnchor),
            shade.heightAnchor.constraint(equalToConstant: 34),
            shade.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            shade.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        frozenShade = shade

        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: sidebarOpen ? openWidth : 0)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarWidth,

            content.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            // Inset below the ~30px titlebar so the terminal's first row doesn't
            // collide with the traffic lights / dir title (ghostty-style top gap).
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        // Drag-resize grab strip pinned over the sidebar's right edge. Lite: no sidebar
        // edge exists — a grab strip at x=0 would just eat clicks on the terminal.
        guard !lite else {
            window?.contentView = root
            return
        }
        let grab = SidebarGrabView()
        grab.translatesAutoresizingMaskIntoConstraints = false
        grab.onDrag = { [weak self] delta in self?.adjustSidebarWidth(by: delta) }
        root.addSubview(grab)
        NSLayoutConstraint.activate([
            grab.topAnchor.constraint(equalTo: root.topAnchor),
            grab.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            grab.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            grab.widthAnchor.constraint(equalToConstant: 5),
        ])

        window?.contentView = root
    }

    private func adjustSidebarWidth(by delta: CGFloat) {
        setSidebarWidth(sidebarWidth.constant + delta)
    }

    /// Absolute sidebar-width setter (drag + Settings panel), clamped + persisted.
    func setSidebarWidth(_ w: CGFloat) {
        guard !lite else { return }   // Settings fans this out to every window
        let clamped = w.clamped(to: 160...420)
        sidebarWidth.constant = clamped
        openWidth = clamped
        UserDefaults.standard.set(Double(clamped), forKey: "VestaSidebarWidth")
        // Any visible width means the sidebar is open — keep the toggle state (and the
        // persisted bit) in sync so ⌘B isn't a dead press after resizing while collapsed.
        sidebarOpen = true
        UserDefaults.standard.set(true, forKey: "VestaSidebarOpen")
        sidebar.superview?.layoutSubtreeIfNeeded()
        updateToggleTint()
        syncTitlebarLayout()
    }

    private func makeSidebar() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        v.clipsToBounds = true
        // Glass mode: the blur lives on ROOT (covers sidebar + titlebar strip); the sidebar
        // is just the surface color demoted to a tint OVER that blur. Solid otherwise.
        v.layer?.backgroundColor = VestaConfig.shared.glassSidebar
            ? surface.withAlphaComponent(VestaConfig.shared.sidebarOpacity).cgColor : surface.cgColor

        // single right-edge hairline (white @0.07)
        let edge = NSView()
        edge.translatesAutoresizingMaskIntoConstraints = false
        edge.wantsLayer = true
        edge.layer?.backgroundColor = hair(0.07).cgColor
        v.addSubview(edge)

        // WORKSPACES header — pinned below the titlebar, NOT part of the scrolling list.
        let header = makeHeaderRow(count: 0)
        header.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(header)

        // The scrolling workspace list.
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        // Side insets so the outlined cards float instead of touching the sidebar edges.
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 0)
        projectsStack = stack   // setSidebar clears + refills it

        // Scroll the list so many workspaces don't grow the window. A flipped clip view
        // anchors content to the top; the appearance tracks the surface so the overlay scroller
        // knob matches the theme instead of defaulting to a light system knob.
        let scroll = OverlayScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentView = FlippedClipView()
        scroll.contentView.drawsBackground = false
        scroll.documentView = stack
        applyScrollAppearance(scroll)
        projScroll = scroll

        let footBlock = makeFooter()

        v.addSubview(scroll)
        v.addSubview(footBlock)

        NSLayoutConstraint.activate([
            edge.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            // Start below the ~34px titlebar so the divider doesn't slice through the title strip.
            edge.topAnchor.constraint(equalTo: v.topAnchor),   // runs through the titlebar strip
            edge.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            edge.widthAnchor.constraint(equalToConstant: 1),

            header.topAnchor.constraint(equalTo: v.topAnchor, constant: 44),   // clears the titlebar
            header.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: v.trailingAnchor),

            scroll.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: footBlock.topAnchor, constant: -8),

            // Document (stack) fills the clip width; its height is intrinsic → scrolls when tall.
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),

            footBlock.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            footBlock.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            footBlock.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        ])
        return v
    }

    /// Match the scroller knob to the surface: a dark surface gets the dark appearance (light
    /// knob), a light surface the aqua appearance — so the overlay scroller never clashes.
    private func applyScrollAppearance(_ scroll: NSScrollView) {
        let c = surface.usingColorSpace(.deviceRGB)
        let lum = c.map { 0.299 * $0.redComponent + 0.587 * $0.greenComponent + 0.114 * $0.blueComponent } ?? 0
        scroll.appearance = NSAppearance(named: lum < 0.5 ? .darkAqua : .aqua)
    }

    // MARK: – Row builders

    /// WORKSPACES section header (count only — the + lives in the titlebar now).
    private func makeHeaderRow(count: Int) -> NSView {
        sectionLabel("WORKSPACES", count: String(format: "%02d", count))
    }

    /// Group DIVIDER: ▾ name ── hairline ── count. A group is purely visual packaging over a
    /// contiguous run of workspaces — a grouping label, not a card; the workspace rows below
    /// carry the visual weight (cmux-style). Click = collapse/expand; there is no + (a group
    /// owns no directory, so "new workspace" only makes sense in the titlebar).
    private func makeGroupRow(_ g: SidebarGroup) -> NSView {
        let tint = g.color ?? theme.accent
        // A group reads as "active" when it holds the active workspace — the same weight
        // the old project divider carried.
        let active = g.members.contains { $0.active }

        let nameLabel = NSTextField(labelWithString: "\(g.collapsed ? "▸" : "▾") \(g.name)")
        nameLabel.font = Fonts.mono(11, medium: active)
        nameLabel.textColor = active ? tint : tint.withAlphaComponent(0.75)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hairline = NSView()
        hairline.translatesAutoresizingMaskIntoConstraints = false
        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = hair(0.08).cgColor
        hairline.heightAnchor.constraint(equalToConstant: 1).isActive = true
        hairline.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // Member count is always visible (collapsed or not — no information lost).
        let count = NSTextField(labelWithString: "\(g.members.count)")
        count.font = Fonts.mono(9.5)
        count.textColor = txt(.faint)
        count.alignment = .center
        count.translatesAutoresizingMaskIntoConstraints = false

        // Fixed-width trailing slot, same 18pt column the section header's count uses.
        let slot = NSView()
        slot.translatesAutoresizingMaskIntoConstraints = false
        slot.setContentHuggingPriority(.required, for: .horizontal)
        slot.toolTip = "workspaces in \(g.name)"
        slot.addSubview(count)
        NSLayoutConstraint.activate([
            slot.widthAnchor.constraint(equalToConstant: 18),
            count.centerXAnchor.constraint(equalTo: slot.centerXAnchor),
            count.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
        ])

        let content = NSStackView(views: [nameLabel, hairline, slot])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = 8
        content.translatesAutoresizingMaskIntoConstraints = false

        let row = TaggedRow()
        row.tag1 = g.groupIndex
        row.isGroupHeader = true
        row.translatesAutoresizingMaskIntoConstraints = false
        row.wantsLayer = true
        row.layer?.cornerRadius = 5
        row.hoverHighlight = false   // dividers don't need a hover wash

        row.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 11),
            content.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
            content.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: 26),
        ])

        row.toolTip = "click to collapse/expand · drag to reorder · right-click for options"
        row.onClick = { [weak self] in self?.onToggleGroup(g.groupIndex) }
        row.menu = makeGroupMenu(g)
        row.identity = g.id
        wireDrag(row, isMember: false)
        return row
    }

    /// Workspace CARD: outlined, self-sizing — title row (label + plain-text meta) over up
    /// to 4 verbatim scrollback lines (TailStore). Heat is paint only: the inner-left rail
    /// tints while the workspace waits for you (attention), never the geometry.
    /// × is hover-revealed; the whole card selects. `groupIdx` is the enclosing group's
    /// index (−1 for a top-level workspace) — it picks the member drag lane. `groups` are the
    /// move-to targets for the context menu (caller drops the row's own group).
    private func makeWorkspaceRow(_ w: SidebarWorkspace, groupIdx: Int = -1,
                                  groups: [(id: String, name: String)] = []) -> NSView {
        let active = w.active
        // Per-workspace tint (nil ⇒ the theme accent): drives the heat rail, the meta run
        // and the card outline, so a colored workspace reads as its own thing.
        let tint = w.color ?? theme.accent

        let label = NSTextField(labelWithString: w.label)
        label.font = Fonts.mono(12, medium: active)
        label.textColor = active ? txt(.full) : txt(.dim)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // Chip-free meta: ⊞panes · ●dirty · :port · age — one dim run of text.
        // metaTip is composed from the SAME conditionals so the legend explains exactly
        // the parts that are present — nothing more, nothing less.
        var meta: [String] = []
        var metaTip: [String] = []
        if w.paneCount > 1 { meta.append("⊞\(w.paneCount)"); metaTip.append("⊞\(w.paneCount) — panes in this workspace") }
        if w.dirty > 0 { meta.append("●\(w.dirty)"); metaTip.append("●\(w.dirty) — uncommitted changes") }
        if let port = w.ports.first { meta.append(":\(port)"); metaTip.append(":\(port) — listening port") }
        switch w.heat {
        case .need:
            meta.append(w.heatAge ?? "●")
            metaTip.append("\(w.heatAge ?? "●") — rang while in background (unseen; click to clear)")
        case .warn:
            meta.append("✗ · \(w.heatAge ?? "now")")
            metaTip.append("✗ · \(w.heatAge ?? "now") — last command failed \(w.heatAge ?? "just now") ago (unseen; click to clear)")
        case .ok:
            meta.append("✓ · \(w.heatAge ?? "now")")
            metaTip.append("✓ · \(w.heatAge ?? "now") — last command succeeded \(w.heatAge ?? "just now") ago (unseen; click to clear)")
        case .none: break
        }
        var titleViews: [NSView] = [label]
        // Split schematic (vesta-sidebar-panes): the REAL split topology, focused pane lit.
        if VestaConfig.shared.sidebarPanes, w.paneCount > 1 {
            // Real topology; a missing glyph (shouldn't happen for paneCount > 1) just
            // draws a single unfocused cell rather than lying with a count grid.
            let schematic = PaneSchematic(layout: w.layout ?? .leaf(focused: false),
                                          accent: tint, dim: txt(.faint))
            schematic.toolTip = "split layout — focused pane highlighted (vesta-sidebar-panes)"
            titleViews.insert(schematic, at: 0)
        }
        var trailing: [NSView] = []
        if !meta.isEmpty {
            let m = NSTextField(labelWithString: meta.joined(separator: " · "))
            m.font = Fonts.mono(9.5)
            m.textColor = switch w.heat {
            case .need, .ok: tint
            case .warn: Self.heatAmber
            case .none: txt(.faint)
            }
            m.setContentCompressionResistancePriority(.required, for: .horizontal)
            m.setContentHuggingPriority(.required, for: .horizontal)
            m.toolTip = metaTip.joined(separator: " · ")   // built-in legend for the glyph run
            trailing.append(m)
        }
        // A top-level workspace carries its own branch: there is no project row above it to
        // hold one any more. Grouped workspaces stay quiet — the group already packages them.
        if let branch = w.branch, !w.grouped {
            let b = NSTextField(labelWithString: "⎇ \(branch)")
            b.font = Fonts.mono(9.5)
            b.textColor = txt(.faint)               // dim, whatever the heat run is doing
            b.lineBreakMode = .byTruncatingTail
            b.toolTip = "⎇ \(branch) — git branch of this workspace's folder"
            // Truncate the branch BEFORE the workspace label (which is already .defaultLow).
            b.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(240), for: .horizontal)
            b.setContentHuggingPriority(.required, for: .horizontal)
            trailing.append(b)
        }
        if !trailing.isEmpty {
            titleViews += trailing
            // Reserve the top-right corner so the revealed × never covers the meta text.
            let pad = NSView()
            pad.translatesAutoresizingMaskIntoConstraints = false
            pad.widthAnchor.constraint(equalToConstant: 14).isActive = true
            titleViews.append(pad)
        }
        let title = NSStackView(views: titleViews)
        title.orientation = .horizontal
        title.alignment = .centerY
        title.spacing = 6

        var rows: [NSView] = [title]
        if !w.tail.isEmpty {
            let lines = w.tail.suffix(TailStore.maxLines).map { (t: String) -> NSView in
                let l = NSTextField(labelWithString: t)
                l.font = Fonts.mono(9)
                l.textColor = txt(.faint)
                l.lineBreakMode = .byTruncatingTail
                l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                return l
            }
            let tailStack = NSStackView(views: lines)
            tailStack.orientation = .vertical
            tailStack.alignment = .leading
            tailStack.spacing = 2
            let rule = NSView()
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.wantsLayer = true
            rule.layer?.backgroundColor = hair(0.10).cgColor
            rule.layer?.cornerRadius = 1
            rule.widthAnchor.constraint(equalToConstant: 2).isActive = true
            let tail = NSStackView(views: [rule, tailStack])
            tail.orientation = .horizontal
            tail.alignment = .top
            tail.spacing = 7
            tail.toolTip = "last output of this workspace's focused pane (vesta-sidebar-tails)"
            rule.heightAnchor.constraint(equalTo: tailStack.heightAnchor).isActive = true
            rows.append(tail)
        }

        let content = NSStackView(views: rows)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 5
        content.translatesAutoresizingMaskIntoConstraints = false
        title.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true

        // The row captures its paneID: a sidebar rebuilt between hover and click (another
        // window closing a workspace) must not let this × kill whatever slid into w.index.
        let closeBtn = tinyButton(symbol: "xmark", label: "Close workspace") { [weak self] in
            self?.onCloseWorkspace(w.index, w.treeID)
        }
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.alphaValue = 0   // hover-revealed: no permanent destructive target

        // Heat rail (paint only, never geometry): bright tint = waiting for you,
        // amber = unseen failure, soft tint = unseen success. At rest the rail is blank —
        // EXCEPT when the workspace carries its own color, which then rests on the rail so a
        // color set from the context menu is always visible (the active card shows it in its
        // background + outline instead). Uncolored workspaces paint exactly as before.
        let railColor: NSColor = switch w.heat {
        case .need: tint
        case .warn: Self.heatAmber
        case .ok:   tint.withAlphaComponent(0.45)
        // Resting sits BELOW .ok's 0.45: at equal alpha a merely-colored workspace was
        // indistinguishable from one reporting an unseen success. Identity, not a signal —
        // the outline + wash below carry most of the color's visibility.
        case .none: active ? .clear : (w.color?.withAlphaComponent(0.35) ?? .clear)
        }
        let bar = accentBar(railColor)

        let row = TaggedRow()
        row.tag1 = w.index
        row.groupIdx = groupIdx
        row.translatesAutoresizingMaskIntoConstraints = false
        row.wantsLayer = true
        row.layer?.cornerRadius = 7
        row.layer?.borderWidth = 1
        // Outline: the plain hairline (white) at the old alphas, UNLESS the workspace carries
        // its own color — a 1px line at hairline alpha renders a color invisible, so colored
        // cards get a stronger outline plus a faint wash. Uncolored cards look exactly as before.
        row.layer?.borderColor = w.color.map { $0.withAlphaComponent(active ? 0.55 : 0.32) }?.cgColor
            ?? NSColor.white.withAlphaComponent(active ? 0.16 : 0.07).cgColor
        row.layer?.backgroundColor = active
            ? tint.withAlphaComponent(0.07).cgColor
            : (w.color?.withAlphaComponent(0.05) ?? .clear).cgColor
        row.onHover = { [weak closeBtn] inside in closeBtn?.alphaValue = inside ? 1 : 0 }
        // Row-level legend for the heat paint (rail + tinted meta) — only when it's lit.
        switch w.heat {
        case .need: row.toolTip = "rang while in background — click to open"
        case .warn: row.toolTip = "last command failed (exit shown on the amber rail) — unseen since \(w.heatAge ?? "just now")"
        case .ok:   row.toolTip = "last command succeeded — unseen since \(w.heatAge ?? "just now")"
        case .none: break
        }

        row.addSubview(bar); row.addSubview(content); row.addSubview(closeBtn)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 1),
            bar.topAnchor.constraint(equalTo: row.topAnchor, constant: 5),
            bar.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -5),
            bar.widthAnchor.constraint(equalToConstant: 2),

            // Title pinned to the card TOP (never centered) — tails grow downward.
            content.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -8),
            content.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 11),
            content.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),

            closeBtn.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -7),
            closeBtn.topAnchor.constraint(equalTo: row.topAnchor, constant: 6),
            closeBtn.widthAnchor.constraint(equalToConstant: 16),
            closeBtn.heightAnchor.constraint(equalToConstant: 16),

            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
        ])

        row.onClick = { [weak self] in self?.onSelectWorkspace(w.index) }
        row.onDoubleClick = { [weak self] in
            self?.promptRenameWorkspace(w.index, current: w.label)
        }
        row.menu = makeWorkspaceMenu(w, groups: groups)
        row.identity = w.treeID
        // Grouped workspaces reorder INSIDE their group (member lane); a top-level
        // workspace is its own unit in the top-level lane, alongside group headers.
        wireDrag(row, isMember: w.grouped)
        return row
    }

    // MARK: – Drag-to-reorder

    /// Interactive drag: the grabbed row floats and neighbours slide to open a same-size gap
    /// (replacing the old static insertion line). Mechanism — a bitmap snapshot of the row
    /// follows the cursor while the real row stays in the stack at alpha 0 to HOLD the gap; on
    /// each midpoint crossing we animate the stack's OWN arrangedSubview reordering (never
    /// hand-position arranged frames), so the drag can't desync from the layout NSStackView
    /// reasserts. Groups reorder as whole blocks; members reorder only within their group.
    private func wireDrag(_ row: TaggedRow, isMember: Bool) {
        row.isSessionRow = isMember
        row.draggable = true
        row.onPressBegin = { [weak self] in self?.suppressRebuild = true }
        row.onPressEnd   = { [weak self] in self?.endPress() }
        row.onDragBegin = { [weak self, weak row] in guard let self, let row else { return }; self.beginDrag(row) }
        row.onDragMove  = { [weak self] pt in self?.moveDrag(to: pt) }
        row.onDragEnd   = { [weak self] commit in self?.endDrag(commit: commit) }
    }

    /// mouseUp on a plain (non-drag) press: un-freeze and replay any rebuild that arrived
    /// during the press. An active drag owns its own teardown (endDrag), never this.
    private func endPress() {
        guard dragRow == nil else { return }
        suppressRebuild = false
        if let p = pendingItems { pendingItems = nil; setSidebar(p) }
    }

    /// The drag lane split into reorder *units* (visual top→bottom), the grabbed unit's index,
    /// and the arranged-subview index where the lane's units begin. A member drag's units are
    /// single sibling rows; the top-level lane's units are whole blocks (group header + its
    /// member rows, or a lone top-level workspace row) so the block moves together while only
    /// its head floats. The lane's units are always a contiguous span of arranged subviews,
    /// which is what lets moveDrag reorder them in place.
    private func laneUnits(for row: TaggedRow) -> (units: [[NSView]], from: Int, rangeStart: Int) {
        let arranged = projectsStack.arrangedSubviews
        if row.isSessionRow {
            let sib = arranged.compactMap { $0 as? TaggedRow }.filter { $0.isSessionRow && $0.groupIdx == row.groupIdx }
            let units = sib.map { [$0] as [NSView] }
            let from = sib.firstIndex { $0 === row } ?? 0
            let start = sib.first.flatMap { first in arranged.firstIndex { $0 === first } } ?? 0
            return (units, from, start)
        }
        // Top-level lane: head each unit with a non-member row and absorb the member rows
        // that follow it → a group block, or a lone top-level workspace row.
        var units: [[NSView]] = []
        var current: [NSView] = []
        for v in arranged {
            if let t = v as? TaggedRow, !t.isSessionRow {
                if !current.isEmpty { units.append(current) }
                current = [v]
            } else {
                current.append(v)
            }
        }
        if !current.isEmpty { units.append(current) }
        let heads = arranged.compactMap { $0 as? TaggedRow }.filter { !$0.isSessionRow }
        let from = heads.firstIndex { $0 === row } ?? 0
        return (units, from, 0)
    }

    /// The group header row under `point` (WINDOW coords) — the drop-on-header target, or nil
    /// for an ordinary reorder. Only a TOP-LEVEL WORKSPACE row can join a group by being
    /// dropped on a header: a dragged header over another header is a plain reorder, and a
    /// member row never leaves its group's lane at all. Neither the dragged row (not a header)
    /// nor its floating snapshot (not an arranged subview) can be its own target.
    private func groupHeaderUnder(_ point: NSPoint, dragged row: TaggedRow) -> TaggedRow? {
        guard !row.isSessionRow, !row.isGroupHeader else { return nil }
        // Header rows are direct subviews of projectsStack, so one window→stack conversion (the
        // same one moveDrag does for the gap math) lets us test their frames directly. Frames
        // are read LIVE, after setVisualGap's permutation — the user drops on what they see.
        let p = projectsStack.convert(point, from: nil)
        return projectsStack.arrangedSubviews
            .compactMap { $0 as? TaggedRow }
            .first { $0.isGroupHeader && $0 !== row && $0.frame.contains(p) }
    }

    /// The currently-arranged row carrying `identity`. Every setSidebar replaces the rows
    /// wholesale, so a reference frozen at pickup can be detached (and its tag1 stale) by the
    /// time the drop commits — re-find by identity instead. `isHeader` keeps the two id
    /// namespaces (Group.id vs PaneTree.paneID) from ever crossing.
    private func arrangedRow(identity: String, isHeader: Bool) -> TaggedRow? {
        projectsStack.arrangedSubviews
            .compactMap { $0 as? TaggedRow }
            .first { $0.identity == identity && $0.isGroupHeader == isHeader }
    }

    /// Self-check hook (chromeSelfCheck): the lane split for the arranged workspace row with
    /// `identity`, as (unit count, grabbed unit's index, lane's first arranged index). The
    /// lane semantics have no UI test; this is the cheap headless cover for them.
    fileprivate func laneProbe(_ identity: String) -> (Int, Int, Int)? {
        guard let row = arrangedRow(identity: identity, isHeader: false) else { return nil }
        let lane = laneUnits(for: row)
        return (lane.units.count, lane.from, lane.rangeStart)
    }

    private func beginDrag(_ row: TaggedRow) {
        // A flick-and-re-grab can start a new drag while the previous drop's settle (≤0.16s)
        // is still animating. Flush that settle's finalize synchronously FIRST — otherwise its
        // completion would later nil this drag's state, strand the new row at alpha 0, and
        // orphan its snapshot as a floating ghost. (Removing the old snapshot in finalize also
        // ends its visible animation — nothing keeps animating against the new drag.)
        flushSettle()
        // The flush may have committed a reorder, whose rebuild replaced the rows and detached
        // the one this press grabbed. Re-target the drag to the fresh row with the same
        // identity so a fast consecutive drag isn't dead: mouse events still route to the old
        // pressed row, but its drag closures only touch controller state (dragRow/…), so the
        // swap is safe — and the fresh row carries the CORRECT post-commit tags for the drop.
        var row = row
        if row.superview !== projectsStack {
            guard let fresh = projectsStack.arrangedSubviews
                .compactMap({ $0 as? TaggedRow })
                .first(where: { $0.identity == row.identity && $0.isSessionRow == row.isSessionRow })
            else { return }   // the grabbed item vanished in the committed rebuild → no drag
            row = fresh
        }
        suppressRebuild = true
        dragRow = row
        let (units, from, rangeStart) = laneUnits(for: row)
        dragUnits = units; dragUnitFrom = from; dragRangeStart = rangeStart
        dragGap = from   // its own slot → an un-moved drop is a no-op
        // Candidate anchor rows (the member row itself, or a block's head) drive the gap math.
        let anchors = units.compactMap { $0.first as? TaggedRow }
        dragMidYs = anchors.map { $0.convert(NSPoint(x: 0, y: $0.bounds.midY), to: nil).y }
        dragLaneMinY = anchors.map { $0.frame.minY }.min() ?? row.frame.minY
        dragLaneMaxY = anchors.map { $0.frame.maxY }.max() ?? row.frame.maxY

        // Float a bitmap snapshot; hide the real row (alpha 0, still arranged) so it holds the
        // gap. addSubview — NOT arranged — so the float never reflows the stack.
        dragOriginFrame = row.frame
        let snap = makeDragSnapshot(of: row)
        snap.frame = row.frame
        projectsStack.addSubview(snap)
        dragSnapshot = snap
        row.alphaValue = 0

        // Seed the drop point from the live cursor: a drag that somehow ends without a single
        // moveDrag must not hit-test against a point left over from the previous drag.
        dragLastPoint = window?.mouseLocationOutsideOfEventStream ?? .zero
        let cursorY = projectsStack.convert(dragLastPoint, from: nil).y
        dragGrabOffset = row.frame.origin.y - cursorY

        // Esc cancels the drag (defensive teardown also lives in endDrag).
        dragEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.endDrag(commit: false); return nil }   // 53 = Escape
            return e
        }
    }

    private func moveDrag(to windowPoint: NSPoint) {
        guard let snap = dragSnapshot else { return }
        dragLastPoint = windowPoint   // where the drop will be decided (see endDrag)
        // Float the snapshot with the cursor, clamped to the lane (sessions can't leave their
        // project's rows; a divider can't leave the divider column).
        let cursorY = projectsStack.convert(windowPoint, from: nil).y
        let clamped = min(max(cursorY + dragGrabOffset, dragLaneMinY), dragLaneMaxY - snap.frame.height)
        snap.frame.origin.y = clamped

        // Gap from the FROZEN original midpoints, never the live sliding ones — reading the
        // animated positions would feed back and oscillate. Same dropGap contract as before.
        guard !dragMidYs.isEmpty else { return }
        let gap = Workspace.dropGap(midYs: dragMidYs, cursorY: windowPoint.y)
        if gap != dragGap { dragGap = gap; setVisualGap(gap, animated: true) }
    }

    /// Reorder the lane's units so the grabbed unit lands at `gap` (Workspace.movedOrder — the
    /// same pure permutation the model commits), then let NSStackView relayout. Wrapped in an
    /// NSAnimationContext so neighbour frames glide instead of jumping. We reorder from the
    /// pristine `dragUnits` every time, so the state is a pure function of `gap` (never drifts).
    /// Known cosmetic wobble: the 10px custom group spacing follows the ORIGINAL rows during a
    /// permutation — accepted; the committed rebuild in finalize restores the spacing exactly.
    private func setVisualGap(_ gap: Int, animated: Bool) {
        let mutate = { [self] in
            let order = Workspace.movedOrder(count: dragUnits.count, from: dragUnitFrom, gap: gap)
            let flat = order.flatMap { dragUnits[$0] }
            for (i, v) in flat.enumerated() {
                projectsStack.insertArrangedSubview(v, at: dragRangeStart + i)   // moves if already arranged
            }
            if let snap = dragSnapshot {   // keep the float above the reshuffled rows
                projectsStack.addSubview(snap, positioned: .above, relativeTo: nil)
            }
            projectsStack.layoutSubtreeIfNeeded()
        }
        guard animated else { mutate(); return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            mutate()
        }
    }

    /// Bitmap the row into a floating, layer-backed sibling with a soft lift shadow.
    private func makeDragSnapshot(of view: NSView) -> NSView {
        let img = NSImage(size: view.bounds.size)
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            img.addRepresentation(rep)
        }
        let host = NSView()
        host.wantsLayer = true
        host.layer?.contents = img
        host.layer?.contentsGravity = .resizeAspectFill
        host.layer?.cornerRadius = view.layer?.cornerRadius ?? 0
        host.layer?.shadowColor = NSColor.black.cgColor
        host.layer?.shadowOpacity = 0.35
        host.layer?.shadowRadius = 7
        host.layer?.shadowOffset = CGSize(width: 0, height: -2)
        host.alphaValue = 0.97
        return host
    }

    private func endDrag(commit: Bool, animated: Bool = true) {
        guard suppressRebuild, !dragSettling else { return }   // idempotent — Esc, mouseUp, window-close, settle can all fire
        // Drop the Esc monitor synchronously — it must never leak, even if the settle is async.
        if let m = dragEscMonitor { NSEvent.removeMonitor(m); dragEscMonitor = nil }

        let row = dragRow
        let snap = dragSnapshot
        let gap = dragGap
        let from = dragUnitFrom   // the grabbed unit's slot in its lane, frozen at pickup
        // Drop-on-header is decided HERE, not in finalize: it needs the cursor's last window
        // point against the LIVE row frames, and finalize's rebuild destroys both. Non-nil ⇒
        // join that group INSTEAD of reordering (the two are mutually exclusive); a cancelled
        // drag (Esc, window close) never gets here with commit == true, so it does neither.
        var joinGroup: String? = nil
        if commit, let row { joinGroup = groupHeaderUnder(dragLastPoint, dragged: row)?.identity }

        // Finalize: tear down drag state, then replay the stash + commit EXACTLY as before.
        let finalize = { [weak self] in
            guard let self else { return }
            snap?.removeFromSuperview(); self.dragSnapshot = nil
            row?.alphaValue = 1
            self.dragRow = nil
            self.dragUnits = []
            self.dragSettling = false
            self.suppressRebuild = false
            let pending = self.pendingItems; self.pendingItems = nil
            guard commit, let row else {
                self.setSidebar(pending ?? self.lastItems)   // cancelled → rebuild from latest truth
                return
            }
            // Replay the freshest stashed render FIRST: a no-op drop (gap==from, or the
            // identity-mismatch abort — exactly the case where the store changed mid-drag)
            // fires no broadcast, and the stash would otherwise be silently dropped. The
            // model call below uses the frozen tags + identity, so rebuilding first is safe.
            if let pending { self.setSidebar(pending) }
            // Dropped on a group header → join that group; never also reorder. moveToGroup
            // takes a flat INDEX and (unlike the reorder ops) has no identity guard of its own,
            // so do the guarding here: re-find both ends by identity in the just-rebuilt stack
            // and use the row's FRESH tag1. Either one gone (closed / ungrouped mid-drag) ⇒
            // no-op, rather than moving some other workspace into some other group.
            if let joinGroup {
                guard let live = self.arrangedRow(identity: row.identity, isHeader: false),
                      self.arrangedRow(identity: joinGroup, isHeader: true) != nil else { return }
                self.onMoveToGroup(live.tag1, joinGroup)
                return
            }
            // row.identity travels with the drop: the store can mutate mid-drag (another
            // window, `vesta kill`, a shell exiting) — the model verifies the item at the
            // frozen index is still the one that was picked up, else aborts as a no-op.
            if row.isSessionRow { self.onReorderMember(row.groupIdx, from, gap, row.identity) }
            else { self.onReorderTopLevel(from, gap, row.identity) }
            // The reorder renders immediately (handleChange → store.renderNow).
        }

        // Teardown paths that can't animate (window closing) finalize synchronously.
        guard animated, let snap, let row else { finalize(); return }
        dragSettling = true
        // Stash the finalize so beginDrag (flick-and-re-grab) and willClose can flush it
        // synchronously; the animation completion runs it only if still pending. flushSettle
        // nils before invoking → exactly one finalize, on whichever path fires first.
        pendingFinalize = finalize
        // Settle the float into the gap (commit) or back to its origin (cancel), THEN finalize —
        // the row visibly lands before the model rebuild swaps in the identical committed order.
        // A drop-on-header settles into the same GAP (the animation is gap-based and the row's
        // real landing spot — the end of the group's span — isn't laid out yet); it reads a
        // touch off for one frame, then finalize's committed rebuild snaps it exactly right.
        let target = commit ? row.frame : dragOriginFrame
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            if !commit { self.setVisualGap(self.dragUnitFrom, animated: false) }   // slide neighbours home
            snap.animator().frame = target
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.flushSettle() }   // completion arrives on main
        })
    }

    /// Run the in-flight settle's finalize NOW (or no-op if none / already run). The single
    /// funnel for the settle completion, a new drag's flush, and willClose — niling before
    /// invoking is what makes the finalize exactly-once across all three.
    private func flushSettle() {
        guard let f = pendingFinalize else { return }
        pendingFinalize = nil
        f()
    }

    /// A 2px rounded accent left-edge bar (shared by project + session rows).
    private func accentBar(_ color: NSColor) -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 1
        bar.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        bar.layer?.backgroundColor = color.cgColor
        return bar
    }

    // MARK: – Workspace / group rename + recolor (right-click context menu)

    /// Preset tints (mockup-friendly muted tones). "Reset" clears back to the accent.
    private static let colorPresets: [(String, NSColor)] = [
        ("Mint",   NSColor(srgbRed: 0.55, green: 0.73, blue: 0.66, alpha: 1)),
        ("Blue",   NSColor(srgbRed: 0.46, green: 0.62, blue: 0.80, alpha: 1)),
        ("Violet", NSColor(srgbRed: 0.64, green: 0.56, blue: 0.82, alpha: 1)),
        ("Amber",  NSColor(srgbRed: 0.85, green: 0.68, blue: 0.40, alpha: 1)),
        ("Rose",   NSColor(srgbRed: 0.84, green: 0.52, blue: 0.56, alpha: 1)),
        ("Slate",  NSColor(srgbRed: 0.58, green: 0.60, blue: 0.64, alpha: 1)),
    ]

    /// 12×12 filled rounded swatch for the color submenu.
    // ponytail: cache the rasterized swatch per color — every sidebar rebuild remade one
    // NSImage (lockFocus) per preset × row. Colors are a fixed handful; no eviction.
    private static var swatchCache: [NSColor: NSImage] = [:]
    private static func swatch(_ color: NSColor) -> NSImage {
        if let img = swatchCache[color] { return img }
        let size = NSSize(width: 12, height: 12)
        let img = NSImage(size: size)
        img.lockFocus()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 3, yRadius: 3).addClip()
        color.setFill(); NSRect(origin: .zero, size: size).fill()
        img.unlockFocus()
        swatchCache[color] = img
        return img
    }

    /// Shared "Color ▸" submenu — presets + reset, both routed through one setter, so the
    /// workspace and group menus can't drift apart.
    private func colorMenuItem(_ set: @escaping (NSColor?) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (label, color) in Self.colorPresets {
            let entry = BlockMenuItem(title: label) { set(color) }
            entry.image = Self.swatch(color)
            sub.addItem(entry)
        }
        sub.addItem(.separator())
        sub.addItem(BlockMenuItem(title: "Reset to accent") { set(nil) })
        item.submenu = sub
        return item
    }

    /// Right-click menu of a workspace card. `groups` are the move-to targets — the caller has
    /// already dropped the row's OWN group (moving a workspace where it already is is a no-op).
    /// Rebuilt with the row on every setSidebar pass, so it always reflects current truth.
    private func makeWorkspaceMenu(_ w: SidebarWorkspace, groups: [(id: String, name: String)]) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(BlockMenuItem(title: "Rename…") { [weak self] in
            self?.promptRenameWorkspace(w.index, current: w.label)
        })
        menu.addItem(colorMenuItem { [weak self] color in self?.onSetWorkspaceColor(w.index, color) })
        menu.addItem(BlockMenuItem(title: "New worktree workspace…") { [weak self] in
            self?.promptWorktree(w.index, id: w.treeID)
        })

        // Grouping. An ungrouped workspace can start a group around itself; a grouped one
        // already has one, so it only moves (or leaves).
        menu.addItem(.separator())
        if !w.grouped {
            menu.addItem(BlockMenuItem(title: "New group from workspace") { [weak self] in
                self?.onGroupFromWorkspace(w.index)
            })
        }
        if !groups.isEmpty || w.grouped {
            let move = NSMenuItem(title: "Move to group", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for g in groups {
                sub.addItem(BlockMenuItem(title: g.name) { [weak self] in self?.onMoveToGroup(w.index, g.id) })
            }
            if w.grouped {
                if !groups.isEmpty { sub.addItem(.separator()) }
                sub.addItem(BlockMenuItem(title: "Remove from group") { [weak self] in
                    self?.onMoveToGroup(w.index, nil)
                })
            }
            move.submenu = sub
            menu.addItem(move)
        }

        menu.addItem(.separator())
        menu.addItem(BlockMenuItem(title: "Close Workspace") { [weak self] in
            self?.confirmCloseWorkspace(w.index, name: w.label, id: w.treeID)
        })
        return menu
    }

    /// Right-click menu of a group divider. Ungroup keeps every workspace (only the packaging
    /// goes); Remove Group closes them — hence the confirm on one and not the other.
    private func makeGroupMenu(_ g: SidebarGroup) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(BlockMenuItem(title: "Rename…") { [weak self] in
            self?.promptRenameGroup(g.groupIndex, current: g.name)
        })
        menu.addItem(colorMenuItem { [weak self] color in self?.onSetGroupColor(g.groupIndex, color) })
        menu.addItem(BlockMenuItem(title: g.dir.map { "Default Folder: \(abbreviateHome($0))…" }
                                   ?? "Set Default Folder…") { [weak self] in
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Set"
            panel.message = "New workspaces in “\(g.name)” open here"
            if let d = g.dir { panel.directoryURL = URL(fileURLWithPath: d) }
            panel.begin { resp in
                if resp == .OK, let url = panel.url { self?.onSetGroupDir(g.id, url.path) }
            }
        })
        if g.dir != nil {
            menu.addItem(BlockMenuItem(title: "Clear Default Folder") { [weak self] in
                self?.onSetGroupDir(g.id, nil)
            })
        }
        menu.addItem(BlockMenuItem(title: "Ungroup (keep workspaces)") { [weak self] in
            self?.onUngroup(g.groupIndex)
        })

        menu.addItem(.separator())
        menu.addItem(BlockMenuItem(title: "Remove Group…") { [weak self] in
            self?.confirmRemoveGroup(g.groupIndex, name: g.name, count: g.members.count)
        })
        return menu
    }

    /// A confirm whose FIRST button destroys something must not answer itself: AppKit gives
    /// button 0 the Return key equivalent, so a stray Return (or a held-down key from the
    /// terminal underneath) would close workspaces and kill their shells. Mark it destructive
    /// (red, per HIG) and take Return away — the only ways out are a deliberate click or Esc,
    /// which AppKit keeps on the "Cancel" button. Return is deliberately left inert rather
    /// than reassigned to Cancel: an NSButton has ONE key equivalent, so giving Cancel "\r"
    /// would take Esc away from it, trading one lost escape hatch for another.
    private static func disarmReturn(_ alert: NSAlert) {
        guard let destructive = alert.buttons.first else { return }
        destructive.hasDestructiveAction = true
        destructive.keyEquivalent = ""
    }

    /// Removing a group tears down the live workspaces inside it — confirm first.
    private func confirmRemoveGroup(_ gi: Int, name: String, count: Int) {
        let alert = NSAlert()
        alert.messageText = "Remove “\(name)”?"
        alert.informativeText = "This closes the group's \(count) workspace\(count == 1 ? "" : "s") and any running programs in them."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        Self.disarmReturn(alert)
        if alert.runModal() == .alertFirstButtonReturn { onRemoveGroup(gi) }
    }

    /// Closing a workspace kills its panes — confirm on the menu path (the hover × stays the
    /// quick, no-questions route).
    private func confirmCloseWorkspace(_ i: Int, name: String, id: String?) {
        let alert = NSAlert()
        alert.messageText = "Close “\(name)”?"
        alert.informativeText = "This closes running programs in this workspace."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        Self.disarmReturn(alert)
        if alert.runModal() == .alertFirstButtonReturn { onCloseWorkspace(i, id) }
    }

    /// Lazy native rename: a small modal NSAlert with a text field (group context menu).
    private func promptRenameGroup(_ gi: Int, current: String) {
        let alert = NSAlert()
        alert.messageText = "Rename group"
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            onRenameGroup(gi, field.stringValue)
        }
    }

    /// Native rename prompt for a workspace (double-click a workspace card).
    private func promptRenameWorkspace(_ i: Int, current: String) {
        let alert = NSAlert()
        alert.messageText = "Rename workspace"
        alert.informativeText = "Leave blank to clear the name and use the folder name."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            onRenameWorkspace(i, field.stringValue)   // blank ⇒ setName clears it
        }
    }

    /// Prompt for a branch name to create a git-worktree-isolated workspace.
    private func promptWorktree(_ i: Int, id: String?) {
        let alert = NSAlert()
        alert.messageText = "New worktree workspace"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "branch name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let branch = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !branch.isEmpty else { return }
            onNewWorktree(i, branch, id)
        }
    }

    // MARK: – Shared helpers

    /// Tiny SF Symbol button with a block action (avoids selector boilerplate for inline lambdas).
    private func tinyButton(symbol: String, label: String, action: @escaping () -> Void) -> NSButton {
        let btn = BlockButton(action: action)
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.title = ""
        btn.imagePosition = .imageOnly
        btn.setAccessibilityLabel(label)
        let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .light)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(cfg)
        btn.contentTintColor = txt(.faint)
        return btn
    }

    /// Tiny uppercase dim label with wide letter-spacing + right-aligned count.
    private func sectionLabel(_ s: String, count: String) -> NSView {
        let l = NSTextField(labelWithString: "")
        l.attributedStringValue = NSAttributedString(string: s, attributes: [
            .font: Fonts.inst(9.5),
            .foregroundColor: txt(.faint),
            .kern: 1.3,
        ])
        l.translatesAutoresizingMaskIntoConstraints = false

        let c = NSTextField(labelWithString: count)
        c.font = Fonts.inst(9.5)
        c.textColor = txt(.faint).withAlphaComponent(0.7)
        c.alignment = .center
        c.translatesAutoresizingMaskIntoConstraints = false
        c.toolTip = "workspaces"
        wsCount = c   // pinned header builds this once; setSidebar updates its value

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(l)
        row.addSubview(c)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
            l.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            // Same column as the group rows' count slot: 18pt centered, 10 from the edge.
            c.widthAnchor.constraint(equalToConstant: 18),
            c.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
            c.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: 16),
        ])
        return row
    }

    /// Footer: status line(s) atop a hairline, then a dim version line.
    private func makeFooter() -> NSView {
        let block = NSView()
        block.translatesAutoresizingMaskIntoConstraints = false

        let topHair = NSView()
        topHair.translatesAutoresizingMaskIntoConstraints = false
        topHair.wantsLayer = true
        topHair.layer?.backgroundColor = hair(0.07).cgColor

        footer = NSTextField(labelWithString: "▌ normal")
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.font = Fonts.inst(10)
        footer.textColor = txt(.dim)
        footer.lineBreakMode = .byTruncatingTail
        footer.cell?.usesSingleLineMode = true
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let version = NSTextField(labelWithString: Updater.currentVersion)
        version.translatesAutoresizingMaskIntoConstraints = false
        version.font = Fonts.inst(9.5)
        version.textColor = txt(.faint)
        version.toolTip = "vesta version — updates appear here"
        version.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Update indicator (hidden until an update is available / downloading / ready).
        // Clickable: starts the download, or relaunches once the new version is staged.
        let upd = UpdateBadge { [weak self] in self?.onUpdate?() }
        upd.font = Fonts.inst(10)
        upd.translatesAutoresizingMaskIntoConstraints = false
        upd.isHidden = true
        upd.setContentCompressionResistancePriority(.required, for: .horizontal)
        updateBadge = upd

        // ONE line: status left (truncates, full text in tooltip), update + version right —
        // the footer never stacks, so plugin status can't grow it into a column of clutter.
        let rows = NSStackView()
        rows.orientation = .horizontal
        rows.alignment = .centerY
        rows.spacing = 10
        rows.translatesAutoresizingMaskIntoConstraints = false
        // Gravity split: status hugs the left, update badge + version ANCHOR to the
        // sidebar's right edge instead of trailing the status text.
        rows.addView(footer, in: .leading)
        rows.addView(upd, in: .trailing)
        rows.addView(version, in: .trailing)

        block.addSubview(topHair)
        block.addSubview(rows)
        NSLayoutConstraint.activate([
            topHair.leadingAnchor.constraint(equalTo: block.leadingAnchor),
            topHair.trailingAnchor.constraint(equalTo: block.trailingAnchor),
            topHair.topAnchor.constraint(equalTo: block.topAnchor),
            topHair.heightAnchor.constraint(equalToConstant: 1),

            rows.leadingAnchor.constraint(equalTo: block.leadingAnchor, constant: 16),
            rows.trailingAnchor.constraint(equalTo: block.trailingAnchor, constant: -12),
            rows.topAnchor.constraint(equalTo: topHair.bottomAnchor, constant: 12),
            rows.bottomAnchor.constraint(equalTo: block.bottomAnchor, constant: -12),
        ])
        return block
    }

    /// Set by AppDelegate → opens the update flow when the sidebar badge is clicked.
    var onUpdate: (() -> Void)?
    private var updateBadge: UpdateBadge?

    /// Drive the sidebar update indicator. `text == nil` hides it; otherwise it shows the
    /// status (accent) and is clickable when `clickable` (available / ready states).
    func setUpdateStatus(_ text: String?, clickable: Bool) {
        guard let b = updateBadge else { return }
        if let text {
            b.stringValue = text
            b.textColor = theme.accent
            b.isClickable = clickable
            b.isHidden = false
        } else {
            b.isHidden = true
        }
    }

    // MARK: – Titlebar accessory (toggle · + · dir)

    private func buildTitlebarAccessory() {
        let acc = NSTitlebarAccessoryViewController()
        acc.layoutAttribute = .leading

        // ponytail: wide fixed frame — tabs gone from top strip so full width is free.
        // 700 gives plenty of room for the dir label without clipping.
        let host = NSView(frame: NSRect(x: 0, y: 0, width: max(240, 700), height: 30))

        let btn = NSButton()
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.title = ""
        btn.imagePosition = .imageOnly
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .light)
        btn.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Toggle sidebar")?
            .withSymbolConfiguration(cfg)
        btn.contentTintColor = txt(.dim)
        btn.target = self
        btn.action = #selector(toggleSidebarAction)
        btn.isHidden = lite      // no sidebar to toggle; path/pill/bell stay
        toggleButton = btn

        dirLabel = NSTextField(labelWithString: "")
        dirLabel.translatesAutoresizingMaskIntoConstraints = false
        dirLabel.attributedStringValue = dirAttributed("vesta")
        dirLabel.lineBreakMode = .byTruncatingTail
        dirLabel.cell?.usesSingleLineMode = true

        let pill = NSTextField(labelWithString: "PREFIX")
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.font = Fonts.inst(9.5)
        pill.alignment = .center
        pill.textColor = theme.accent                         // color sync: theme.accent
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 4
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = theme.accent.cgColor        // color sync: theme.accent
        pill.layer?.backgroundColor = theme.accent.withAlphaComponent(0.12).cgColor
        pill.isHidden = true
        host.addSubview(pill)
        prefixPill = pill

        // New-workspace +, promoted from the WORKSPACES header — pinned (via syncTitlebarLayout)
        // to the sidebar's right edge so it reads as the sidebar's own titlebar action.
        let plus = BlockButton(action: { [weak self] in self?.onNewWorkspace() })
        plus.translatesAutoresizingMaskIntoConstraints = false
        plus.isBordered = false
        plus.bezelStyle = .regularSquare
        plus.title = ""
        plus.imagePosition = .imageOnly
        plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New workspace")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
        plus.contentTintColor = txt(.dim)
        plus.toolTip = "New workspace (⌘T)"   // ⌘N is New Window — the + makes a workspace
        newWorkspaceBtn = plus

        host.addSubview(btn)
        host.addSubview(plus)
        host.addSubview(dirLabel)

        // Dynamic constant (set by syncTitlebarLayout): the accessory host doesn't know where
        // the sidebar edge is — it starts after the traffic lights — so the + is positioned by
        // live sidebar width minus the host's own origin, and the path label trails it.
        let plusLead = plus.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 140)
        plusLeading = plusLead

        NSLayoutConstraint.activate([
            btn.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 6),
            btn.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            btn.widthAnchor.constraint(equalToConstant: 22),
            btn.heightAnchor.constraint(equalToConstant: 22),

            plusLead,
            plus.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            plus.widthAnchor.constraint(equalToConstant: 18),
            plus.heightAnchor.constraint(equalToConstant: 18),

            // 26 = 10 gap past the + plus a 16pt inset beyond the sidebar hairline, so the
            // path never sits flush against the edge (the + trails the sidebar by -10).
            dirLabel.leadingAnchor.constraint(equalTo: plus.trailingAnchor, constant: 26),
            dirLabel.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            dirLabel.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor, constant: -10),

            pill.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            pill.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            pill.heightAnchor.constraint(equalToConstant: 16),
            pill.widthAnchor.constraint(greaterThanOrEqualToConstant: 52),
        ])

        // Keep the dir label from overlapping the prefix pill when it's visible.
        // .defaultHigh so it yields to the looser host-trailing bound when the pill is hidden.
        let dirVsPill = dirLabel.trailingAnchor.constraint(lessThanOrEqualTo: pill.leadingAnchor, constant: -8)
        dirVsPill.priority = .defaultHigh
        dirVsPill.isActive = true

        acc.view = host
        titlebarAccessory = host
        window?.addTitlebarAccessoryViewController(acc)
        buildBellAccessory()
        DispatchQueue.main.async { [weak self] in self?.syncTitlebarLayout() }  // after first layout
        // Fullscreen hides the traffic lights → the accessory host's origin shifts, which
        // would leave the cluster misaligned until the next sidebar interaction. Re-sync.
        for n in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(forName: n, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTitlebarLayout() }
            }
        }
    }

    /// Track the sidebar edge from the titlebar: the + hugs the sidebar's right edge and the
    /// path label trails it into the TERMINAL column. Host coords differ from window coords
    /// (traffic lights sit before the accessory), so subtract the host origin.
    func syncTitlebarLayout() {
        guard let host = titlebarAccessory, host.window != nil else { return }
        let hostX = host.convert(NSPoint.zero, to: nil).x
        newWorkspaceBtn?.isHidden = !sidebarOpen      // collapsed: no sidebar edge to hug
        // Collapsed: the + is hidden but still anchors the path label (dir = plus.trailing + 26),
        // so park it left instead of leaving the path 84pt out. -6 → 10pt after the visible
        // toggle; lite hides the toggle too, so -36 → 8pt after the traffic lights.
        plusLeading?.constant = sidebarOpen ? max(40, openWidth - hostX - 28) : (lite ? -36 : -6)
    }

    /// The notifications bell, in its OWN trailing titlebar accessory so it pins to the
    /// window's rightmost edge (the leading accessory above holds the toggle/+/path).
    private func buildBellAccessory() {
        let acc = NSTitlebarAccessoryViewController()
        acc.layoutAttribute = .trailing
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 34, height: 30))

        let bell = NSButton()
        bell.translatesAutoresizingMaskIntoConstraints = false
        bell.isBordered = false
        bell.bezelStyle = .regularSquare
        bell.title = ""
        bell.imagePosition = .imageOnly
        bell.image = NSImage(systemSymbolName: "bell", accessibilityDescription: "Notifications")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        bell.contentTintColor = txt(.faint)
        bell.toolTip = "Notifications"
        bell.target = self
        bell.action = #selector(bellAction)
        bellButton = bell

        let dot = NSView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = theme.accent.cgColor
        dot.isHidden = true
        bellDot = dot

        host.addSubview(bell); host.addSubview(dot)
        NSLayoutConstraint.activate([
            bell.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            bell.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            bell.widthAnchor.constraint(equalToConstant: 20),
            bell.heightAnchor.constraint(equalToConstant: 20),
            bell.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 2),
            dot.trailingAnchor.constraint(equalTo: bell.trailingAnchor, constant: 1),
            dot.topAnchor.constraint(equalTo: bell.topAnchor, constant: 1),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
        ])
        acc.view = host
        bellAccessory = host
        window?.addTitlebarAccessoryViewController(acc)
    }

    /// Match the titlebar strip to the terminal's display state: frozen (workspace live in
    /// another window) shows the opaque shade so the strip dims with the snapshot below it.
    func setContentFrozen(_ frozen: Bool) {
        frozenShade?.isHidden = !frozen
    }

    /// Onboarding "clean slate": hide every titlebar accessory (sidebar toggle, +, path,
    /// prefix pill) so only the traffic lights remain. Restored when onboarding ends.
    func setChromeHidden(_ hidden: Bool) {
        titlebarAccessory?.isHidden = hidden
        bellAccessory?.isHidden = hidden
    }

    @objc private func bellAction() { onBell?() }

    /// Reflect the unread-notification count on the bell (dot shown when > 0).
    func setUnread(_ n: Int) { bellDot?.isHidden = (n == 0) }

    /// "name / path" → name bold (full), "/" faint, path dim. 11.5px.
    private func dirAttributed(_ raw: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let parts = raw.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let name = parts.first ?? raw
        result.append(NSAttributedString(string: name, attributes: [
            .font: Fonts.mono(11.5, medium: true),
            .foregroundColor: txt(.full),
        ]))
        if parts.count > 1, !parts[1].isEmpty {
            result.append(NSAttributedString(string: "/", attributes: [
                .font: Fonts.mono(11.5),
                .foregroundColor: txt(.faint),
            ]))
            result.append(NSAttributedString(string: parts[1], attributes: [
                .font: Fonts.mono(11.5),
                .foregroundColor: txt(.dim),
            ]))
        }
        return result
    }

    private func padded(_ view: NSView, left: CGFloat, right: CGFloat) -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: left),
            view.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -right),
            view.topAnchor.constraint(equalTo: wrap.topAnchor),
            view.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        return wrap
    }

    // MARK: – Actions

    @objc private func toggleSidebarAction() { toggleSidebar() }

    func toggleSidebar() {
        guard !lite else { return }   // ⌘B is a no-op in a lite window
        sidebarOpen.toggle()
        UserDefaults.standard.set(sidebarOpen, forKey: "VestaSidebarOpen")   // remember across launches
        // Set the model constant DIRECTLY (authoritative), then animate only the layout pass.
        // Driving the constant through .animator() changes it incrementally over the duration, so
        // a competing layout — e.g. setSidebar() firing while an agent streams output — interrupts
        // the animation and freezes the constant partway, parking the sidebar half-collapsed.
        // Use openWidth (updated by drag) so ⌘B restores to whatever drag set.
        sidebarWidth.constant = sidebarOpen ? openWidth : 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true
            sidebar.superview?.layoutSubtreeIfNeeded()
        }
        updateToggleTint()
        syncTitlebarLayout()
    }

    private func updateToggleTint() {
        toggleButton?.contentTintColor = txt(.dim)
    }
}

// MARK: – Supporting types

/// A row/view that carries its model indices for gesture handlers.
/// Index values are read at tap-time from the view — never captured in closures
/// that outlive a setSidebar rebuild — so they cannot go stale.
final class TaggedRow: NSView {
    var tag1 = 0             // flat workspace index, or group index on a header row
    var groupIdx = -1        // enclosing group (−1 ⇒ top-level) — picks the member drag lane
    var isGroupHeader = false   // true ⇒ group divider, not a workspace card
    // false ⇒ the TOP-LEVEL lane (group headers + ungrouped workspace rows);
    // true ⇒ the member lane inside one group. Named for the old session rows it replaced.
    var isSessionRow = false
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?   // hover-revealed actions (×)
    var hoverHighlight = true        // background wash on hover (off for divider rows)

    // Drag-to-reorder. onClick fires on mouseUp only if the press never crossed the drag
    // threshold, so a plain click still selects/collapses exactly as before. AppKit routes
    // the whole drag/up sequence to the mouseDown view even across a sidebar rebuild, so the
    // captured indices in these closures stay valid to the drop.
    var draggable = false
    var identity = ""                      // stable id (Group.id / PaneTree.paneID) — drop-time guard
    var onDragBegin: (() -> Void)?
    var onDragMove: ((NSPoint) -> Void)?   // cursor in window coords
    var onDragEnd: ((Bool) -> Void)?       // commit flag (false ⇒ cancelled)
    // Every press freezes sidebar rebuilds for its (~100ms) duration: with the click
    // resolved at mouseUp, a ~1Hz rebuild between down and up would detach this row and
    // AppKit doesn't guarantee mouseUp delivery to a detached view — the click got lost.
    var onPressBegin: (() -> Void)?
    var onPressEnd: (() -> Void)?
    private var pressAt: NSPoint?
    private var dragging = false
    private static let dragThreshold: CGFloat = 4   // px before a click becomes a drag

    // Claim every click on the row EXCEPT over real buttons (the +/× actions).
    // Decorative subviews (labels, caret, dot) would otherwise swallow the click
    // and the row's mouseDown would never fire — that's why collapse/select looked dead.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let b = hit as? NSButton {
            // A hover-revealed button at alpha 0 still hit-tests in AppKit — an invisible ×
            // must never eat a click (that's a destructive mis-click). Fall through to the row.
            return b.alphaValue > 0.01 ? b : self
        }
        return bounds.contains(convert(point, from: superview)) ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let d = onDoubleClick { d(); return }
        // Defer the click to mouseUp so a press that turns into a drag doesn't also
        // select/collapse. Non-draggable rows still resolve on mouseUp identically.
        pressAt = event.locationInWindow
        dragging = false
        onPressBegin?()   // freeze rebuilds for the whole press, not just once dragging
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggable, let start = pressAt else { return }
        if !dragging {
            let p = event.locationInWindow
            guard hypot(p.x - start.x, p.y - start.y) >= Self.dragThreshold else { return }
            dragging = true
            onDragBegin?()
        }
        onDragMove?(event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        if dragging {
            onDragEnd?(true)   // owns the un-freeze + rebuild
        } else {
            // Un-freeze BEFORE the click: the click's own model mutation re-renders fresh,
            // and a stale pending rebuild must never land on top of that.
            onPressEnd?()
            if pressAt != nil { onClick?() }   // plain click → select / collapse
        }
        pressAt = nil
        dragging = false
    }

    // Light hover highlight so rows feel interactive.
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(t); tracking = t
        // Rows are rebuilt (≤1/s) while output streams; a stationary cursor gets no fresh
        // mouseEntered, which would leave the hover-revealed ×/+ invisible-forever. Re-assert.
        if let w = window {
            let p = convert(w.mouseLocationOutsideOfEventStream, from: nil)
            if bounds.contains(p), bounds.width > 0 { setHovered(true) }
        }
    }
    /// Single hover implementation — the mouseEntered/Exited overrides and the
    /// rebuild re-assert all funnel here, so no path ever needs a synthetic NSEvent.
    private func setHovered(_ inside: Bool) {
        onHover?(inside)
        guard hoverHighlight else { return }
        if inside, (layer?.backgroundColor.flatMap { $0.alpha } ?? 0) < 0.01 {
            layer?.backgroundColor = NSColor(white: 1, alpha: 0.04).cgColor
        } else if !inside, let bg = layer?.backgroundColor, bg.alpha <= 0.05 {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }
}

/// Tiny split-topology schematic on a session card (vesta-sidebar-panes): up to four
/// cells, the first (focused) lit. ponytail: count-based layout, not the real split tree.
/// The session card's split schematic: draws the REAL layout tree — nested splits at
/// their (clamped) ratios, focused pane lit in accent. Deep trees produce slivers at
/// 18×12; they still read as "many panes". ponytail: no minimum-cell redistribution.
final class PaneSchematic: NSView {
    private let glyph: PaneGlyph
    private let accent: NSColor
    private let dim: NSColor

    init(layout: PaneGlyph, accent: NSColor, dim: NSColor) {
        self.glyph = layout
        self.accent = accent
        self.dim = dim
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 18).isActive = true
        heightAnchor.constraint(equalToConstant: 12).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("no xib") }

    override func draw(_ dirtyRect: NSRect) {
        func paint(_ g: PaneGlyph, in r: NSRect) {
            guard r.width >= 1, r.height >= 1 else { return }
            switch g.kind {
            case let .leaf(focused):
                (focused ? accent.withAlphaComponent(0.55) : dim.withAlphaComponent(0.35)).setFill()
                NSBezierPath(roundedRect: r, xRadius: 1.5, yRadius: 1.5).fill()
            case let .split(vertical, ratio):
                guard g.children.count == 2 else { return }
                let (a, b) = (g.children[0], g.children[1])
                // Clamp so a 90/10 real split still shows both cells at this size.
                let t = CGFloat(min(max(ratio, 0.25), 0.75))
                let gap: CGFloat = 1.5
                if vertical {   // side by side; `a` is the left pane
                    let aw = (r.width - gap) * t
                    paint(a, in: NSRect(x: r.minX, y: r.minY, width: aw, height: r.height))
                    paint(b, in: NSRect(x: r.minX + aw + gap, y: r.minY,
                                        width: r.width - aw - gap, height: r.height))
                } else {        // stacked; `a` is the TOP pane (flipped vs y-up drawing)
                    let ah = (r.height - gap) * t
                    paint(b, in: NSRect(x: r.minX, y: r.minY, width: r.width,
                                        height: r.height - ah - gap))
                    paint(a, in: NSRect(x: r.minX, y: r.maxY - ah, width: r.width, height: ah))
                }
            }
        }
        paint(glyph, in: bounds)
    }
}

/// Opaque fill pinned over the titlebar to defeat AppKit's translucent material. Click-through
/// (returns nil from hitTest) so the titlebar still drags/zooms the window normally.
private final class TitlebarBackingView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Sidebar-footer update indicator: a label that becomes a pointing-hand link while an
/// update is actionable (available → download, or staged → relaunch).
private final class UpdateBadge: NSTextField {
    var isClickable = false { didSet { window?.invalidateCursorRects(for: self) } }
    private let handler: () -> Void
    init(handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        isEditable = false; isBordered = false; drawsBackground = false; isSelectable = false
        lineBreakMode = .byTruncatingTail
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(fire)))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func resetCursorRects() { if isClickable { addCursorRect(bounds, cursor: .pointingHand) } }
    @objc private func fire() { if isClickable { handler() } }
}

/// A list scroll view pinned to overlay scrollers. AppKit re-derives `scrollerStyle`
/// from the system preference — a plugged-in mouse, or "Show scroll bars: Always" —
/// and a legacy scroller paints a full-height track down the list (in the sidebar it
/// reads as a second divider beside the cards) and reserves ~17pt, so rows sit that
/// much short of the inset their constraints ask for. Used by every list in the app;
/// the settings page and config editor stay on the system style, where an always-on
/// scrollbar is the affordance the user asked for and nothing sits under it.
final class OverlayScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set {}   // AppKit reasserting the system style is exactly what we're refusing
    }
}

/// Top-anchored clip view: default NSClipView is bottom-up, which makes a short list sit at the
/// bottom of the scroll area and scroll the wrong way. Flipping anchors content to the top.
private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}

/// NSMenuItem with a stored closure — avoids @objc/#selector for inline menu actions.
private final class BlockMenuItem: NSMenuItem {
    private let block: () -> Void
    init(title: String, block: @escaping () -> Void) {
        self.block = block
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { block() }
}

/// A 6px status dot; mint with a soft glow when selected, dim otherwise.
final class DotView: NSView {
    private var selected = false
    private var accent = NSColor.white
    private var off = NSColor.gray

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(selected: Bool, accent: NSColor, off: NSColor) {
        self.selected = selected; self.accent = accent; self.off = off
        guard let layer else { return }
        layer.cornerRadius = 3
        layer.backgroundColor = (selected ? accent : off).cgColor
        if selected {
            layer.shadowColor = accent.cgColor
            layer.shadowRadius = 3.5
            layer.shadowOpacity = 0.9
            layer.shadowOffset = .zero
            layer.masksToBounds = false
        } else {
            layer.shadowOpacity = 0
        }
    }
    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 2
    }
}

/// Drag-resize grab strip: 5px wide, sets resize-left-right cursor, fires onDrag(delta).
private final class SidebarGrabView: NSView {
    var onDrag: ((CGFloat) -> Void)?
    private var lastX: CGFloat = 0

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with e: NSEvent) {
        lastX = e.locationInWindow.x
    }

    override func mouseDragged(with e: NSEvent) {
        let x = e.locationInWindow.x
        let delta = x - lastX
        lastX = x
        onDrag?(delta)
    }
}

/// NSButton subclass that stores a block action — avoids `@objc` / `#selector`
/// boilerplate for inline lambdas in row builders.
private final class BlockButton: NSButton {
    private var block: () -> Void
    init(action: @escaping () -> Void) {
        self.block = action
        super.init(frame: .zero)
        self.target = self
        self.action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { block() }
}

// MARK: – Comparable clamp helper

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: – Self-check

@MainActor func chromeSelfCheck() {
    // Build a flat sidebar: an expanded group with 2 members, a collapsed group, and a
    // top-level workspace with its own branch. Pure AppKit — no Workspace/ghostty involved.
    let wc = VestaWindowController(theme: Theme(), content: NSView())
    assert(wc.window != nil, "window must exist")

    let m1 = SidebarWorkspace(label: "shell", active: true,  index: 0, treeID: "t0", grouped: true)
    let m2 = SidebarWorkspace(label: "vim",   active: false, index: 1, treeID: "t1", grouped: true)
    let m3 = SidebarWorkspace(label: "relay", active: false, index: 2, treeID: "t2", grouped: true)
    let solo = SidebarWorkspace(label: "scratch", active: false, index: 3,
                                treeID: "t3", branch: "main", grouped: false)
    let items: [SidebarItem] = [
        .group(SidebarGroup(name: "vesta", collapsed: false, id: "g0", groupIndex: 0, members: [m1, m2])),
        .group(SidebarGroup(name: "relay", collapsed: true,  id: "g1", groupIndex: 1, members: [m3])),
        .workspace(solo),
    ]
    wc.setSidebar(items)

    // Calling setSidebar again must not crash (rebuild without leaking constraints)
    wc.setSidebar(items)

    // Drag lanes. Top-level lane (dragging the solo workspace "t3"): 3 units — the expanded
    // group's block (header + its 2 member rows), the collapsed group's lone header, and the
    // solo row itself at index 2 — spanning the stack from arranged index 0. Member lane
    // (dragging "t1", the 2nd member of group 0): only its 2 in-group siblings, itself at
    // index 1, starting at arranged index 1 (right after that group's header).
    assert(wc.laneProbe("t3").map { $0 == (3, 2, 0) } ?? false, "top-level lane: solo is unit 2 of 3")
    assert(wc.laneProbe("t1").map { $0 == (2, 1, 1) } ?? false, "member lane: 2 siblings, dragged is #1")
    assert(wc.laneProbe("t2") == nil, "a collapsed group's members render no rows — no lane")

    wc.setStatus("▌ normal · ⎇ main ↑1 · 2 dirty")
    wc.setDir("vesta / ~/dev/vesta")

    // toggleSidebar twice must leave sidebar open and not crash
    wc.toggleSidebar(); wc.toggleSidebar()

    assert(wc.window?.contentView?.subviews.count ?? 0 >= 2, "sidebar + content present")
    wc.setPrefixArmed(true)
    wc.setPrefixArmed(false)   // toggling must not crash and leaves the pill hidden

    // Lite controller: sidebar never built into rows, ⌘B dead, setSidebar a no-op.
    let lc = VestaWindowController(theme: Theme(), content: NSView(), lite: true)
    lc.setSidebar(items)
    assert(lc.laneProbe("t0") == nil, "lite: setSidebar renders no rows")
    lc.toggleSidebar()          // must stay collapsed (no crash, no reopen)
    lc.setSidebarWidth(300)     // Settings fan-out must not resurrect the sidebar
    lc.setSidebar(items)
    assert(lc.laneProbe("t0") == nil, "lite: still no rows after toggle/resize attempts")
    print("chromeSelfCheck OK")
}
