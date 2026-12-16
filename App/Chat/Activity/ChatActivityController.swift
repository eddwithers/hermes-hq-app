import UIKit

// The chat screen's side of the activity stream (docs/spec/1x-activity.md): the shelf above the composer (§4–§7), the
// row input for the Tool Call Styles and After Reply › Hide (§10), the fold (fade in place, one removal, slide — never a
// height animation, owner on build 188), In Header's tappable status line and its live Steps sheet (§10.4), the
// complete step sheet (§12), Show / Hide Steps on a reply, and the goal's actions (§6.4). `ChatViewController` owns one
// and calls it at the places marked `[activity]`.

@MainActor final class ChatActivityController: NSObject {
    weak var chat: ChatViewController?
    let shelf = ActivityShelfView()
    private var shelfHeight: NSLayoutConstraint?
    /// The shelf's foot over what it sits on (`shelfGap`).
    private var shelfBottom: NSLayoutConstraint?
    private weak var queueCard: UIView?
    /// What the shelf sits on (its top is the shelf's bottom + the gap).
    private weak var shelfBase: UIView?
    /// The shelf's side constraints (constant = the composer row's side inset, so the column lines up).
    private var shelfSides: [NSLayoutConstraint] = []
    private var sideInset: CGFloat = ChatMetrics.composerSideDown
    private let statusTap = UIControl()
    private var installed = false
    private var attached = false
    private var settingsObserver: NSObjectProtocol?
    private var teammateWaitsObserver: NSObjectProtocol?
    /// The shelf's height is changing: the transcript's rows on screen stay where they are (§7.3).
    private(set) var shelfChanging = false

    // Shelf state (screen-only)
    private var openPieces: Set<ShelfPieceKind> = []
    private var selectedSubagent: String?
    private var steerDrafts: [String: String] = [:]
    private var steerFeedback: [String: SubagentsBody.Feedback] = [:]
    private var steerBusy: Set<String> = []
    /// The selected child as last seen live: its detail can stay a moment after it ends (while you type to it).
    private var selectedSnapshot: SubagentProgress?
    /// The selected child that ended and was announced (once).
    private var announcedEnd: String?
    /// Preview-only providers have no ActivityStore. Real chats keep acknowledgments in their account's store.
    private var readHelperFailures: Set<String> = []
    /// The last displayed unread snapshot; the ActivityStore owns its lifetime across turns and screens.
    private var unreadHelperFailures: [String: SubagentProgress] = [:]
    /// Terminal snapshots survive the roster's next message.start, so earlier batches keep their details.
    private var retainedHelpers: [String: SubagentProgress] = [:]
    private var retainedHelperTails: [String: SubagentTail] = [:]
    private weak var helperStatusSheet: HelperStatusSheetViewController?
    private var helperRequestID: String?
    private var helperSheetSelected: String?
    /// Inline `"<anchorId>|helpers"` row IDs on the latest turn that cover a live or failed helper; checked on scroll
    /// in O(visibleCells) so a scrolled-off helper line surfaces in the Activity pill without rebuilding the plan.
    private var trackedHelperAnchorRowIDs: Set<String> = []
    private var lastVisibleHelperAnchors: Set<String> = []
    /// A done goal or a finished Previous tasks list you hid from the shelf (memory only, while the app runs; no
    /// gateway call). Keyed by the bot, the goal's title and start, or the list's items.
    private static var hiddenPieces: Set<String> = []
    private lazy var subagentsBody = SubagentsBody()
    private lazy var tasksBody = TasksBody()
    private lazy var previousBody = TasksBody()
    private lazy var goalBody = GoalBody()
    /// [background] The chat's running background commands (`process.list`), the Background tasks chip's rows.
    private(set) var backgroundTasks: [BackgroundProcess] = []
    /// [background] The job whose detail page is open inside the Background card (nil: list view).
    private var selectedBackground: String?
    /// [background] Observed poll timing and output freshness per job id.
    private var backgroundTiming: [String: BackgroundTaskTiming] = [:]
    /// [background] The last raw output tail seen for each job, to detect live output updates across polls.
    private var backgroundLastTails: [String: String] = [:]
    /// [background] Commands whose Stop went out (their row says "Stopping…" until the list drops them).
    private var backgroundStopping: Set<String> = []
    private var backgroundPoll: Task<Void, Never>?
    private lazy var backgroundBody: BackgroundTasksBody = {
        let body = BackgroundTasksBody()
        body.onSelect = { [weak self] id in
            guard let self else { return }
            self.selectedBackground = id
            self.updateShelf(animated: true)
            if id != nil { DispatchQueue.main.async { [weak self] in self?.revealSelectedBackground() } }
        }
        body.onStop = { [weak self] id in self?.stopBackground(id) }
        return body
    }()
    /// [background] How often the list is read while a command runs or the bot works (the desktop's own 5 s).
    static let backgroundPollSeconds: Double = 5
    /// [v0.23.3] Unsettled `message_agent` deliveries from this bot (`bot_delivery.list`, Bot Chat only).
    private(set) var teammateWaits: [BotDeliveryRow] = []
    private var lastVisibleTeammates: [BotDeliveryRow] = []
    private var teammatesUnsupported = false
    private var teammatesAwaitingReady = false
    private var teammatesPoll: Task<Void, Never>?
    private lazy var teammatesBody: TeammateWaitsBody = {
        let body = TeammateWaitsBody()
        body.onOpen = { [weak self] target in
            self?.openTeammate(target)
        }
        body.onDismiss = { [weak self] id, state in
            self?.dismissTeammate(id, state: state)
        }
        return body
    }()

    // Steps (Hide fold, Show Steps)
    private var revealedFallback: Set<String> = []
    /// Replies whose steps were brought back (Show Steps): kept by the session while the app runs (§10.5).
    private var revealed: Set<String> {
        get { provider?.revealedSteps ?? revealedFallback }
        set { if let p = provider { p.revealedSteps = newValue } else { revealedFallback = newValue } }
    }
    private var folding: Set<String> = []
    /// Replies that turned done while on screen: their action row waits for the fold's removal (one motion).
    private var holdingActions: Set<String> = []
    private var workingSeen: Set<String> = []
    /// The fold whose one removal is next (its message id); until it lands, every apply notes where the rows were.
    private var foldPending: String?
    private var slideWanted = false
    private var flipFrames: [String: CGFloat]?
    private var revealPending: String?
    /// Content views a fold faded, with the cell and row they belong to: they come back only when the fold's removal
    /// lands, or at once if their cell went on to show another row (an unrelated apply never pops them back).
    private var faded: [(view: UIView, cell: ChatBaseCell, rowId: String)] = []
    // Generated images that wouldn't load (their rows are the link row until a retry).
    private var failedImages: Set<String> = []
    /// The open child last reported to the session (the tail read follows it, §4.4).
    private var reportedChild: String??
    private var inLayoutChange = false
    #if DEBUG
    /// Per-frame motion sampler for the UI tests (`-HQDebugMotionProbe YES`).
    private(set) var motionProbe: ActivityMotionProbe?
    #endif
    private weak var stepsSheet: StepsListViewController?
    private var stepsSheetMessage: String??
    private weak var openStepDetail: StepDetailViewController?
    /// [browser] The browser chip's words (App/Browser/BrowserChatCard.swift), nil while the bot isn't browsing.
    var browserChip: (words: String, asking: Bool)? {
        didSet {
            if installed { updateShelf(animated: true) }
            chat?.onBrowserChipChanged?()
        }
    }
    /// [browser] The chip was tapped (opens Watch Browser).
    var onBrowserChip: (() -> Void)?
    /// [browser] The chat came on screen / left it.
    var onAttachedChange: ((Bool) -> Void)?
    /// [browser] The chat's running state or status changed.
    var onStateChange: (() -> Void)?
    /// [browser] The chat's browser card (kept as long as the screen).
    var browserCard: AnyObject?
    /// [phone-calls] The call chip's words (App/PhoneCalls/PhoneChatChip.swift), nil while this chat has no call on.
    var phoneChip: (words: String, asking: Bool)? { didSet { if installed { updateShelf(animated: true) } } }
    /// [phone-calls] The chip was tapped (opens the call sheet).
    var onPhoneChip: (() -> Void)?
    /// [phone-calls] The chat's call chip (kept as long as the screen).
    var phoneCard: AnyObject?

    init(chat: ChatViewController) {
        self.chat = chat
        super.init()
    }

    func uninstall() {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        if let teammateWaitsObserver {
            NotificationCenter.default.removeObserver(teammateWaitsObserver)
            self.teammateWaitsObserver = nil
        }
        ActivityClock.shared.unsubscribe(self)
        backgroundPoll?.cancel()        // [background]
        backgroundPoll = nil
        teammatesPollToken = nil
        teammatesPoll?.cancel()
        teammatesPoll = nil
    }

    isolated deinit {
        uninstall()
    }

    var provider: ChatActivityProviding? { chat?.session as? ChatActivityProviding }

    // MARK: Install (viewDidLoad)

    /// `shelfBase`: the view the shelf sits on (integration: the voice memo notice, itself on the queue card; its top is
    /// the queue card's while collapsed). Nil = the queue card.
    func install(queueCard: UIView, statusAnchor: NSLayoutYAxisAnchor, shelfBase: UIView? = nil) {
        guard !installed, let chat else { return }
        installed = true
        self.queueCard = queueCard
        self.shelfBase = shelfBase ?? queueCard
        let view = chat.view!
        ActivityCells.register(in: chat.tableView)
        shelf.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(shelf, belowSubview: chat.composer)
        let height = shelf.heightAnchor.constraint(equalToConstant: 0)
        shelfHeight = height
        shelf.onMetricsChange = { [weak self] in self?.updateShelf(animated: false) }
        shelf.onToggle = { [weak self] in
            guard let self else { return }
            // [phone-calls] Owner 2026-11-21: one tap on the chat's call notice opens the call. With the pill folded
            // and the call its only current word, or the only thing that needs you, the tap goes straight there.
            if !self.shelf.expanded, self.openPieces.isEmpty, self.opensCallDirectly {
                self.onPhoneChip?()
                return
            }
            // A detail returns to the overview first. Folding never clears helper selection or drafts.
            if !self.openPieces.isEmpty {
                self.acknowledgeOpenHelperFailure()
                self.subagentsBody.endEditing(true)
                self.openPieces.removeAll()
            } else {
                self.shelf.expanded.toggle()
                if self.shelf.expanded {
                    if let urgent = self.shelf.summary.singleAttentionKind {
                        if urgent == .goal { self.openPieces = [.goal] }
                        if urgent == .teammates { self.openPieces = [.teammates] }
                        if urgent == .subagents {
                            self.openPieces = [.subagents]
                            self.selectedSubagent = self.unreadHelperFailures.values.sorted { $0.id < $1.id }.first?.id
                        }
                    } else if self.shelf.visiblePieces.map(\.kind) == [.teammates] {
                        self.openPieces = [.teammates]
                    }
                }
            }
            self.updateShelf(animated: true)
        }
        // [collapse-all] The expanded header's trailing ⌃: straight back to the pill from any depth (a category's detail,
        // a helper's page under it). Reopening starts at the overview; Steer drafts are kept.
        shelf.onCollapseAll = { [weak self] in
            guard let self else { return }
            self.acknowledgeOpenHelperFailure()
            self.subagentsBody.endEditing(true)
            self.openPieces.removeAll()
            self.selectedSubagent = nil
            self.selectedBackground = nil
            self.shelf.expanded = false
            self.updateShelf(animated: true)
        }
        sideInset = chat.dockSideInset
        shelfSides = [shelf.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: sideInset),
                      view.trailingAnchor.constraint(equalTo: shelf.trailingAnchor, constant: sideInset)]
        let bottom = shelf.bottomAnchor.constraint(equalTo: (shelfBase ?? queueCard).topAnchor, constant: -shelfGap)
        shelfBottom = bottom
        NSLayoutConstraint.activate(shelfSides + [bottom, height])
        // In Header: the status line takes taps (a 44 pt area hugging the capsule; the capsule itself stays a picture).
        statusTap.translatesAutoresizingMaskIntoConstraints = false
        statusTap.isHidden = true
        statusTap.isAccessibilityElement = true
        statusTap.accessibilityTraits = .button
        statusTap.accessibilityIdentifier = "chat.status.steps"
        statusTap.addTarget(self, action: #selector(statusTapped), for: .touchUpInside)
        view.addSubview(statusTap)
        NSLayoutConstraint.activate([
            statusTap.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusTap.centerYAnchor.constraint(equalTo: statusAnchor, constant: dp(8)),
            statusTap.widthAnchor.constraint(equalToConstant: dp(260)),
            statusTap.heightAnchor.constraint(equalToConstant: dp(44)),
        ])
        settingsObserver = NotificationCenter.default.addObserver(forName: ToolCallSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
        teammateWaitsObserver = NotificationCenter.default.addObserver(forName: TeammateWaitsStore.didChange, object: nil, queue: .main) { [weak self] note in
            guard note.object == nil || (note.object as AnyObject) === TeammateWaitsStore.shared else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.teammateDismissalsChanged() }
            }
        }
        provider?.onActivityChange = { [weak self] in self?.activityChanged() }
        updateShelf(animated: false)
        updateStatusTap()
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HQDebugMotionProbe") { motionProbe = ActivityMotionProbe(controller: self) }
        #endif
    }

    // MARK: Screen lifecycle

    func setAttached(_ on: Bool) {
        if attached && !on { acknowledgeOpenHelperFailure() }
        attached = on
        onAttachedChange?(on)       // [browser]
        reportVisibility(force: true)
        if on { updateShelf(animated: false) } else { ActivityClock.shared.unsubscribe(self) }
        if on { pollBackground() } else { backgroundPoll?.cancel(); backgroundPoll = nil }   // [background]
        if on {
            pollTeammates(immediate: true)
        } else {
            teammatesAwaitingReady = false
            teammatesPollToken = nil
            teammatesPoll?.cancel()
            teammatesPoll = nil
        }
        #if DEBUG
        if on { motionProbe?.start() } else { motionProbe?.stop() }
        #endif
    }

    /// Tells the session whether the chat shows and which child's detail is open (the polls and the tail follow).
    private func reportVisibility(force: Bool = false) {
        let child = attached ? openChild : nil
        guard force || reportedChild != .some(child) else { return }
        reportedChild = .some(child)
        provider?.setActivityVisible(attached, openSubagent: child)
    }

    /// The open page's child while it runs (a finished one's output stays as last read; its tail isn't polled).
    private var openChild: String? {
        let live = { (id: String?) -> String? in
            guard let id, self.provider?.activity.subagents.first(where: { $0.id == id })?.isLive == true else { return nil }
            return id
        }
        if helperStatusSheet?.isVisible == true { return live(helperSheetSelected) }
        if openPieces.contains(.subagents), let sel = live(selectedSubagent) { return sel }
        // [mac-layout] Or the helper open in the inspector's Helpers tab, while it shows.
        if helpersPanel?.viewIfLoaded?.window != nil { return live(panelSelected) }
        return nil
    }

    /// `isRunning` / connection / status words changed.
    func stateChanged() {
        onStateChange?()            // [browser] the card leaves once the turn is over
        updateStatusTap()
        updateShelf(animated: true)
        refreshStepsSheet()
        pollBackground()            // [background] a turn that starts may start a command; one that ends may leave one
        let readyNow = (chat?.session as? LiveChatSession)?.connection == .ready
        pollTeammates(immediate: readyNow && teammatesAwaitingReady)
    }

    // MARK: Waiting on teammates [v0.23.3]

    private var teammatesPollToken: UUID?

    private func dismissTeammate(_ id: String, state: BotDeliveryState) {
        TeammateWaitsStore.shared.dismiss(id, state: state)
        collapseShelfIfTeammatesCleared()
        updateShelf(animated: true)
    }

    private func dismissAllTeammates(_ rows: [BotDeliveryRow]) {
        TeammateWaitsStore.shared.dismissAll(rows)
        collapseShelfIfTeammatesCleared()
        updateShelf(animated: true)
    }

    private func teammateDismissalsChanged() {
        guard installed, !teammateWaits.isEmpty else { return }
        let visible = TeammateWaitsStore.shared.visible(teammateWaits, now: Date().timeIntervalSince1970)
        guard visible != lastVisibleTeammates else { return }
        collapseShelfIfTeammatesCleared()
        updateShelf(animated: true)
    }

    private func collapseShelfIfTeammatesCleared() {
        let remaining = TeammateWaitsStore.shared.visible(teammateWaits, now: Date().timeIntervalSince1970)
        guard remaining.isEmpty else { return }
        openPieces.remove(.teammates)
        if shelf.visiblePieces.allSatisfy({ $0.kind == .teammates }) {
            shelf.expanded = false
        }
    }

    /// Jumps to a teammate's Bot Chat from the Waiting on teammates card without forcing the keyboard open over
    /// a pending approval or clarify prompt, and without stacking duplicate chats on single-pane navigation.
    private func openTeammate(_ target: String) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        openPieces.removeAll()
        shelf.expanded = false
        updateShelf(animated: true)

        guard let root = chat?.view.window.flatMap(AppRoot.tabs) ?? MainTabController.current else { return }
        let bots = root.services.bots
        let resolved = bots.first(where: { $0.id == trimmed })?.id
            ?? bots.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame })?.id
            ?? trimmed

        if let live = chat?.session as? LiveChatSession, live.isBotChat,
           (live.profile.isEmpty ? "default" : live.profile) == resolved {
            return
        }

        if let botsTab = root.controller(for: .bots) {
            if root.selectedViewController !== botsTab {
                #if targetEnvironment(macCatalyst)
                if let split = root.split {
                    split.switchPlace(to: botsTab) { root.pick(botsTab) }
                } else {
                    root.pick(botsTab)
                }
                #else
                root.pick(botsTab)
                #endif
            }
        } else {
            root.select(.bots)
        }

        if root.split?.isDouble != true,
           let stack = root.listStack(.bots),
           let existing = stack.viewControllers.reversed().first(where: {
               guard let vc = $0 as? ChatViewController,
                     let live = vc.session as? LiveChatSession, live.isBotChat else { return false }
               return (live.profile.isEmpty ? "default" : live.profile) == resolved
           }) {
            stack.popToViewController(existing, animated: true)
            return
        }
        root.botsViewController.open(resolved)
    }

    /// Polls `bot_delivery.list` every 5 s while a Bot Chat is visible; stops permanently for this screen if the gateway
    /// responds `-32601` (older Hermes). When `immediate` is true (e.g. returning from a teammate's chat or finishing
    /// reconnect), restarts a sleeping poll so changes clear right away instead of waiting up to 5 s.
    private func pollTeammates(immediate: Bool = false) {
        guard attached, !teammatesUnsupported,
              let live = chat?.session as? LiveChatSession, live.isBotChat else { return }
        if teammatesPoll != nil {
            guard immediate else { return }
            teammatesPollToken = nil
            teammatesPoll?.cancel()
            teammatesPoll = nil
        }
        let profile = live.profile.isEmpty ? "default" : live.profile
        let token = UUID()
        teammatesPollToken = token
        teammatesPoll = Task { [weak self, weak live] in
            var first = true
            while !Task.isCancelled {
                if !first {
                    let idle = self?.teammateWaits.isEmpty ?? true
                    let wait: Duration = idle ? .seconds(30) : .seconds(Self.backgroundPollSeconds)
                    await PowerPolls.wait(wait, floor: .zero)
                }
                first = false
                guard !Task.isCancelled, let live,
                      let attached = self?.attached, attached,
                      self?.teammatesPollToken == token else { break }
                guard live.connection == .ready else {
                    self?.teammatesAwaitingReady = true
                    continue
                }
                self?.teammatesAwaitingReady = false
                do {
                    let result = try await TeammateWaitsAPI.list(client: live.client, profile: profile)
                    guard !Task.isCancelled, let self, self.teammatesPollToken == token else { break }
                    switch result {
                    case .unsupported:
                        self.teammatesUnsupported = true
                        if !self.teammateWaits.isEmpty {
                            self.teammateWaits = []
                            self.lastVisibleTeammates = []
                            self.updateShelf(animated: true)
                        }
                        self.teammatesPoll = nil
                        self.teammatesPollToken = nil
                        return
                    case .rows(let rows):
                        let visible = TeammateWaitsStore.shared.visible(rows, now: Date().timeIntervalSince1970)
                        if rows != self.teammateWaits || visible != self.lastVisibleTeammates {
                            self.teammateWaits = rows
                            self.lastVisibleTeammates = visible
                            self.updateShelf(animated: true)
                        }
                    }
                } catch {
                    // Keep last known deliveries on transient read failure (teammate-waits.tsx).
                }
            }
            if self?.teammatesPollToken == token {
                self?.teammatesPoll = nil
                self?.teammatesPollToken = nil
            }
        }
    }

    // MARK: Background tasks [background]

    /// Reads the chat's running commands now, then every 5 s while one runs or the bot works; stops when neither (the
    /// next turn starts it again). Only while the chat shows. An older Hermes without `process.list` never asks again.
    private func pollBackground() {
        guard attached, backgroundPoll == nil, let live = chat?.session as? LiveChatSession, live.offersRunningCommands else { return }
        backgroundPoll = Task { [weak self, weak live] in
            var first = true
            while !Task.isCancelled {
                if !first { await PowerPolls.wait(.seconds(Self.backgroundPollSeconds), floor: .zero) }
                first = false
                guard !Task.isCancelled, let live, live.offersRunningCommands else { break }
                let list = await live.runningCommands()
                guard !Task.isCancelled, let self else { return }
                if let list { self.showBackground(list) }
                guard !self.backgroundTasks.isEmpty || live.isRunning else { break }
            }
            self?.backgroundPoll = nil
        }
    }

    private func showBackground(_ fetched: [BackgroundProcess]) {
        guard let chat else { return }
        // Each job is named by the bot's own words before the call that started it, read from this chat's transcript
        // (its newest 300 messages: a job started further back is named from its command).
        let messages = Array(chat.session.messages.suffix(300))
        let now = Date().timeIntervalSince1970
        let list = fetched.map { job -> BackgroundProcess in
            var job = job
            if let matched = BackgroundJobWords.match(for: job.command, in: messages) {
                job.botWords = matched.botWords
                job.fullBotWords = matched.fullBotWords
                job.botNote = matched.botNote
                job.fullCommand = matched.fullCommand
            }
            return job
        }
        let ids = Set(list.map(\.id))
        var freshnessChanged = false
        for job in list {
            let priorTail = backgroundLastTails[job.id]
            let priorChanged = backgroundTiming[job.id]?.outputChangedAt
            let changedAt: Double?
            if let serverAt = job.lastOutputAt {
                changedAt = serverAt
            } else if let priorTail, job.tail != priorTail, !job.tail.isEmpty {
                changedAt = now
            } else {
                changedAt = priorChanged
            }
            if changedAt != priorChanged { freshnessChanged = true }
            backgroundLastTails[job.id] = job.tail
            backgroundTiming[job.id] = BackgroundTaskTiming(observedAt: now, outputChangedAt: changedAt)
        }
        backgroundLastTails = backgroundLastTails.filter { ids.contains($0.key) }
        backgroundTiming = backgroundTiming.filter { ids.contains($0.key) }
        backgroundStopping.formIntersection(ids)
        if let sel = selectedBackground, !ids.contains(sel) { selectedBackground = nil }
        if let live = chat.session as? LiveChatSession, let store = provider?.activityStore,
           let rid = provider?.activityRuntimeId ?? live.runtimeSessionId {
            // The Bots and Sessions rows say Working… while it runs, after the chat closes too (the stale check
            // drops it once the gateway no longer counts it).
            store.setProcessClaims(runtimeId: rid, profile: live.profile, storedId: live.storedSessionId,
                                   list.map { ProcessClaim(id: $0.id, running: true) })
        }
        guard list != backgroundTasks || freshnessChanged else { return }
        if backgroundTasks.count != list.count, !list.isEmpty || !backgroundTasks.isEmpty {
            AppLog.trace("jobs", "background tasks on screen: \(backgroundTasks.count) -> \(list.count)")
        }
        backgroundTasks = list
        updateShelf(animated: true)
    }

    /// Stop Task: `process.kill` for that one command; the turn and the others keep running.
    private func stopBackground(_ id: String) {
        guard let live = chat?.session as? LiveChatSession else { return }
        Haptics.play(.selection)
        backgroundStopping.insert(id)
        updateShelf(animated: true)
        Task { [weak self] in
            do {
                try await live.stopCommand(id)
            } catch {
                self?.backgroundStopping.remove(id)
                if let chat = self?.chat { FailureAlert.present(title: "Couldn’t Stop the Task", reason: MenusError.text(error), from: chat) }
            }
            if let list = await live.runningCommands() { self?.showBackground(list) }
            self?.updateShelf(animated: true)
        }
    }

    /// The session's rows changed.
    func sessionChanged() {
        refreshStepsSheet()
        openStepDetail?.refresh()
        refreshHelperStatusSheet()
        if let a = provider?.activity,
           a.hasLiveSubagents || !a.unreadHelperFailures.isEmpty || !unreadHelperFailures.isEmpty {
            updateShelf(animated: true)
        }
    }

    /// Re-evaluates whether a latest-turn helper's inline row scrolled out of sight so the Activity pill surfaces it.
    func viewportChanged() {
        guard installed, !shelfChanging, !trackedHelperAnchorRowIDs.isEmpty,
              let chat, chat.view.window != nil else { return }
        let visible = Set(chat.tableView.visibleCells.compactMap { ($0 as? ChatBaseCell)?.rowId })
        guard !visible.isEmpty else { return }
        let shown = trackedHelperAnchorRowIDs.intersection(visible)
        guard shown != lastVisibleHelperAnchors else { return }
        updateShelf(animated: true)
    }

    private func activityChanged() {
        guard let chat else { return }
        let previous = lastCardKey
        updateShelf(animated: true)
        // The delegate cards follow their children (the ticker, statuses, timers). [perf] Only when what the cards read
        // changed: a todo tick, a goal or a tail read leaves them as they were.
        if cardsNeedRebuild(subagents: provider?.activity.subagents ?? [], turnAnchor: provider?.hiddenTurnAnchor) {
            let ids = Self.helperRebuildMessageIDs(input: chat.input(), previous: previous)
            if !ids.isEmpty { chat.activityRebuild(messageIds: ids) }
        }
        // Display flags may have changed (reasoning on/off, tool progress).
        if let flags = provider?.displayFlags, flags != lastFlags {
            lastFlags = flags
            invalidateCards()
            chat.activityRebuildAll()
        }
    }
    private var lastFlags = DisplayFlags()

    /// What a delegate card reads from the activity (`ActivityRows` cardRow): when it hasn't changed, the cards haven't.
    /// A card that comes to read more (tails, timers) must add it here.
    struct CardKey: Equatable {
        var subagents: [SubagentProgress]
        var turnAnchor: String?
    }

    /// A helper tick changes its request's one anchor. Earlier batches in that request share the same rebuild.
    static func helperRebuildMessageIDs(input: ChatRowBuilder.Input, previous: CardKey?) -> [String] {
        let current = Dictionary(input.activity.subagents.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let before = Dictionary((previous?.subagents ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let changed = Set(current.keys).union(before.keys).filter { current[$0] != before[$0] }
        let plan = input.streamingHelpers ?? HelperStatusRows.Plan(input)
        var oldInput = input
        oldInput.activity.subagents = previous?.subagents ?? []
        oldInput.activity.turnAnchor = previous?.turnAnchor
        let oldPlan = HelperStatusRows.Plan(oldInput)
        var ids: Set<String> = []
        for group in plan.groups + oldPlan.groups where group.helpers.contains(where: { changed.contains($0.id) }) {
            ids.insert(input.messages[group.anchor].id)
        }
        let anchorChanged = previous.map { $0.turnAnchor != input.activity.turnAnchor } ?? true
        if anchorChanged, let request = input.messages.last(where: { $0.role == .user })?.id,
           let group = plan.group(requestID: request) {
            ids.insert(input.messages[group.anchor].id)
        }
        let consolidated = Set(plan.groups.flatMap { $0.members.filter { !$0.steps.isEmpty }.map(\.messageId) })
        for message in input.messages where !consolidated.contains(message.id) {
            guard message.parts.contains(where: { if case .tool(let call) = $0 { return call.name == "delegate_task" }; return false }),
                  ActivityRows.inLatestTurn(message, input: input) || ActivityRows.inLatestTurn(message, input: oldInput) else { continue }
            ids.insert(message.id)
        }
        return input.messages.compactMap { ids.contains($0.id) ? $0.id : nil }
    }
    /// The key the delegate cards were last rebuilt for (nil: rebuild on the next delivery).
    private var lastCardKey: CardKey?

    /// Whether the delegate cards read something new since their last rebuild (and notes it as rebuilt).
    func cardsNeedRebuild(subagents: [SubagentProgress], turnAnchor: String?) -> Bool {
        let key = CardKey(subagents: subagents, turnAnchor: turnAnchor)
        guard key != lastCardKey else { return false }
        lastCardKey = key
        return true
    }

    /// Everything was rebuilt some other way: the next delivery rebuilds the cards whatever it carries.
    func invalidateCards() { lastCardKey = nil }

    /// A Tool Calls setting changed (the settings screen plays its own selection tap, once).
    private func settingsChanged() {
        guard let chat else { return }
        invalidateCards()
        chat.activityRebuildAll()
        updateStatusTap()
    }

    // MARK: Rows input (§9, §10)

    func rowsInput() -> ActivityRowsInput {
        var a = ActivityRowsInput()
        a.style = ToolCallSettings.style
        a.hideSteps = ToolCallSettings.hidesSteps
        a.fileChanges = ToolCallSettings.fileChanges
        a.revealed = revealed
        guard let chat else { return a }
        a.profile = chat.session.profile
        if let p = provider {
            a.showReasoning = p.displayFlags.showReasoning
            a.toolProgressOff = p.displayFlags.toolProgressOff
            rememberHelpers(p.activity)
            a.subagents = p.activity.subagents
            a.retainedSubagents = retainedHelpers.values.sorted {
                $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt
            }
            a.providerWait = p.providerWait
            var seconds: [String: [Int: Double]] = [:]
            for m in chat.session.messages.suffix(40) where m.role == .assistant {
                let s = p.reasoningSeconds(messageId: m.id)
                if !s.isEmpty { seconds[m.id] = s }
            }
            a.reasoningSeconds = seconds
            a.turnAnchor = p.hiddenTurnAnchor
        }
        a.failedImages = failedImages
        a.taskStates = TodoTaskStates.snapshot()   // [chat-mark-done]
        if a.hideSteps { noteFolds() }
        a.folding = folding
        a.holdingActions = holdingActions
        return a
    }

    /// A reply that turned from working to done while on screen folds its steps (§10.5).
    private func noteFolds() {
        guard let chat else { return }
        let messages = chat.session.messages
        let running = chat.session.isRunning
        let anchor = provider?.hiddenTurnAnchor
        for index in max(0, messages.count - 6)..<messages.count where messages[index].role == .assistant {
            let m = messages[index]
            guard m.parts.contains(where: { if case .text = $0 { return false } else { return true } }) else { continue }
            if StepRules.isWorking(m, at: index, in: messages, running: running, turnAnchor: anchor) { workingSeen.insert(m.id); continue }
            guard workingSeen.remove(m.id) != nil, !revealed.contains(m.id), !folding.contains(m.id),
                  StepRules.state(m.parts, working: false) == .done else { continue }
            folding.insert(m.id)
            holdingActions.insert(m.id)
            let id = m.id
            DispatchQueue.main.async { [weak self] in self?.fade(id) }
        }
    }

    // MARK: The fold: fade in place, one removal, slide what moved

    private func stepCells(of messageId: String) -> [ChatBaseCell] {
        guard let chat else { return [] }
        return chat.tableView.visibleCells.compactMap { $0 as? ChatBaseCell }.filter { cell in
            guard cell.rowId.hasPrefix(messageId + "|"), let row = chat.activityRow(id: cell.rowId) else { return false }
            return row.isStepBlock
        }
    }

    private func fade(_ messageId: String) {
        guard let chat else { return }
        let cells = stepCells(of: messageId)
        guard !cells.isEmpty, chat.view.window != nil, !HQMotion.reduced else { finishFold(messageId, slide: false); return }
        #if DEBUG
        motionProbe?.foldStarted(messageId: messageId)
        #endif
        faded += cells.map { (view: $0.contentView, cell: $0, rowId: $0.rowId) }
        let curve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.4, y: 0), controlPoint2: CGPoint(x: 1, y: 1))
        let animator = UIViewPropertyAnimator(duration: HQMotion.fade, timingParameters: curve)
        animator.addAnimations {
            for v in cells.map(\.contentView) {
                v.alpha = 0
                // Scale toward the top-leading corner (the content view is flipped inside the inverted table).
                let w = v.bounds.width, h = v.bounds.height
                v.transform = CGAffineTransform(scaleX: 1, y: -1)
                    .translatedBy(x: -w * 0.015, y: h * 0.015)
                    .scaledBy(x: 0.97, y: 0.97)
            }
        }
        animator.addCompletion { [weak self] _ in self?.finishFold(messageId, slide: true) }
        animator.startAnimation()
    }

    /// Step 2: one update removes the faded steps (and brings the held action row). A stream glide or the send lift
    /// still moving the rows ends first — the slide never runs on top of them (`steps-fold.ts:69-71`).
    private func finishFold(_ messageId: String, slide: Bool, waited: Int = 0) {
        guard let chat else { return }
        if slide, chat.activityMotionBusy, waited < 36 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
                self?.finishFold(messageId, slide: slide, waited: waited + 1)
            }
            return
        }
        #if DEBUG
        motionProbe?.note("finishFold \(messageId) slide=\(slide) busy=\(chat.activityMotionBusy) waited=\(waited)")
        #endif
        folding.remove(messageId)
        holdingActions.remove(messageId)
        foldPending = messageId
        slideWanted = slide && !HQMotion.reduced && !chat.activityMotionBusy
        chat.activityRebuild(messageIds: [messageId])
        if !chat.activityHasStepRows(of: messageId) {
            // Landed in that apply (or nothing was left to remove).
            if foldPending == messageId { landFold() }
        } else {
            // The removal waits for a measure in flight; never leave the steps faded if it doesn't come.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.foldPending == messageId else { return }
                self.landFold()
            }
        }
    }

    private func landFold() {
        foldPending = nil
        slideWanted = false
        flipFrames = nil
        for entry in faded { restore(entry.view) }
        faded = []
    }

    private func restore(_ view: UIView) {
        view.layer.removeAllAnimations()
        view.alpha = 1
        view.transform = CGAffineTransform(scaleX: 1, y: -1)
    }

    /// Before an apply while a fold or a reveal waits: where the rows on screen are (for the slide).
    func willApply() {
        guard slideWanted, foldPending != nil || revealPending != nil, let chat else { return }
        var frames: [String: CGFloat] = [:]
        for case let cell as ChatBaseCell in chat.tableView.visibleCells {
            frames[cell.rowId] = cell.convert(cell.bounds, to: chat.view).minY
        }
        flipFrames = frames
    }

    /// After an apply. Faded cells that now show another row come back at once; the fold's own apply (its steps gone)
    /// brings the faded views back and slides every row that moved from where it was (380 ms); a reveal fades its steps
    /// in (200 ms). Returns whether rows slide (the chat then starts no stream glide of its own).
    @discardableResult
    func didApply() -> Bool {
        faded.removeAll { entry in
            guard entry.cell.rowId != entry.rowId || entry.cell.window == nil else { return false }
            restore(entry.view)
            return true
        }
        guard let chat else { return false }
        var slid = false
        if let id = foldPending, !chat.activityHasStepRows(of: id) {
            let frames = flipFrames
            landFold()
            if let frames { slid = slide(from: frames, fold: true) }
            #if DEBUG
            if !slid { motionProbe?.foldEnded() }
            #endif
        }
        if let id = revealPending, chat.activityHasStepRows(of: id) {
            revealPending = nil
            if let frames = flipFrames, slideWanted { slid = slide(from: frames) || slid }
            flipFrames = nil
            slideWanted = false
            if !HQMotion.reduced {
                for cell in stepCells(of: id) {
                    cell.contentView.alpha = 0
                    UIView.animate(withDuration: HQMotion.fade, delay: 0, options: [.allowUserInteraction]) { cell.contentView.alpha = 1 }
                }
            }
        }
        viewportChanged()
        return slid
    }

    /// Step 3: every visible row that moved starts where it was (a transform equal to old − new) and slides home. Rows
    /// that arrived at the newest end (the reply's action row) travel with the row above them.
    private func slide(from frames: [String: CGFloat], fold: Bool = false) -> Bool {
        guard let chat else { return false }
        let table = chat.tableView
        table.layoutIfNeeded()
        let ordered = (table.indexPathsForVisibleRows ?? []).sorted { $0.row < $1.row }
            .compactMap { table.cellForRow(at: $0) as? ChatBaseCell }
        var deltas: [CGFloat?] = ordered.map { cell in frames[cell.rowId].map { $0 - cell.convert(cell.bounds, to: chat.view).minY } }
        if let known = deltas.firstIndex(where: { $0 != nil }) {
            for i in 0..<known { deltas[i] = deltas[known] }
        }
        var moved: [UITableViewCell] = []
        for (cell, delta) in zip(ordered, deltas) {
            guard let delta, abs(delta) > 0.5 else { continue }
            // The table is flipped: a screen offset of +d is −d in its coordinates.
            cell.transform = CGAffineTransform(translationX: 0, y: -delta)
            moved.append(cell)
        }
        #if DEBUG
        motionProbe?.note("slide \(moved.count) rows: \(zip(ordered, deltas).compactMap { c, d in d.map { "\(c.rowId):\(Int($0))" } })")
        #endif
        guard !moved.isEmpty else { return false }
        let curve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.3, y: 0.1), controlPoint2: CGPoint(x: 0.2, y: 1))
        let animator = UIViewPropertyAnimator(duration: 0.38, timingParameters: curve)   // motion-ok: see the check of `moved` and its callers
        animator.addAnimations { moved.forEach { $0.transform = .identity } }
        #if DEBUG
        if fold { animator.addCompletion { [weak self] _ in self?.motionProbe?.foldEnded() } }
        #endif
        animator.startAnimation()
        return true
    }

    // MARK: Show Steps / Hide Steps (§10.5)

    /// The reply menu's item for `messageId` (nil when it has no steps to show or hide). The menus stream appends it last
    /// (`StepsMenu.item(forMessage:in:)`).
    func stepsMenuItem(forMessage messageId: String) -> UIAction? {
        guard let chat else { return nil }
        let messages = chat.session.messages
        guard let index = messages.lastIndex(where: { $0.id == messageId }), messages[index].role == .assistant else { return nil }
        let m = messages[index]
        let ranTools = !turnSteps(endingAt: messageId).isEmpty
        if ToolCallSettings.style == .header {
            guard ranTools else { return nil }
            return UIAction(title: "Show Steps", image: UIImage(systemName: "list.bullet")) { [weak self] _ in
                self?.openStepsSheet(forMessage: messageId)
            }
        }
        guard ToolCallSettings.hidesSteps else { return nil }
        let hasSteps = m.parts.contains { part in
            switch part {
            case .reasoning: return true
            case .tool(let c): return !ToolCards.isCardTool(c.name) && !(ChatRunSummary.isSilent(c.name) && c.state != .failed)
            case .text: return false
            }
        }
        guard hasSteps else { return nil }
        if revealed.contains(messageId) {
            return UIAction(title: "Hide Steps", image: UIImage(systemName: "list.bullet")) { [weak self] _ in self?.hideSteps(messageId) }
        }
        let working = StepRules.isWorking(m, at: index, in: messages, running: chat.session.isRunning, turnAnchor: provider?.hiddenTurnAnchor)
        guard StepRules.state(m.parts, working: working) == .done else { return nil }
        return UIAction(title: "Show Steps", image: UIImage(systemName: "list.bullet")) { [weak self] _ in self?.showSteps(messageId) }
    }

    private func showSteps(_ id: String) {
        guard let chat else { return }
        revealed.insert(id)
        revealPending = id
        // The rows above make room by sliding, like the fold (the reply keeps its place).
        slideWanted = !HQMotion.reduced && !chat.activityMotionBusy
        chat.activityRebuild(messageIds: [id])
        if revealPending == id && chat.activityHasStepRows(of: id) { revealPending = nil; slideWanted = false; flipFrames = nil }
    }

    private func hideSteps(_ id: String) {
        revealed.remove(id)
        folding.insert(id)
        fade(id)
    }

    // MARK: In Header (§10.4)

    private func updateStatusTap() {
        let on = ToolCallSettings.style == .header && (provider?.statusIsWorking ?? false)
        statusTap.isHidden = !on
        statusTap.accessibilityLabel = "\(chat?.session.statusText ?? "Working"). Show Steps"
    }

    @objc private func statusTapped() {
        Haptics.play(.selection)
        openStepsSheet(forMessage: nil)
    }

    /// The tool calls of the turn that ends with `messageId` (nil: the latest turn), in order.
    private func turnSteps(endingAt messageId: String?) -> [StepsListViewController.Step] {
        guard let chat else { return [] }
        let messages = chat.session.messages
        var end = messages.count - 1
        if let messageId, let i = messages.lastIndex(where: { $0.id == messageId }) { end = i }
        guard end >= 0 else { return [] }
        var start = end
        while start > 0, messages[start - 1].role != .user { start -= 1 }
        var stop = end
        while stop + 1 < messages.count, messages[stop + 1].role != .user { stop += 1 }
        var steps: [StepsListViewController.Step] = []
        for m in messages[start...stop] where m.role == .assistant {
            for case .tool(let call) in m.parts where !(ChatRunSummary.isSilent(call.name) && call.state != .failed) {
                steps.append(.init(messageId: m.id, call: call))
            }
        }
        return steps
    }

    func openStepsSheet(forMessage messageId: String?) {
        guard let chat else { return }
        #if targetEnvironment(macCatalyst)
        // [mac-layout] The live turn's steps open in the inspector beside the chat when the window has one.
        if messageId == nil, let inspector = MacInspector.beside(chat) { inspector.show(.steps); return }
        #endif
        let live = messageId == nil
        let list = StepsListViewController(steps: turnSteps(endingAt: messageId), live: live)
        list.openStep = { [weak self] step in
            guard let self else { return UIViewController() }
            return self.stepDetail(messageId: step.messageId, call: step.call)
        }
        stepsSheet = list
        stepsSheetMessage = .some(messageId)
        chat.present(ChatSheet.wrap(list, title: "Steps"), animated: true)
    }

    /// [mac-layout] The inspector's Steps: the latest turn's, kept live as the sheet is.
    func makeStepsList() -> StepsListViewController {
        let list = StepsListViewController(steps: turnSteps(endingAt: nil), live: true)
        list.openStep = { [weak self] step in
            guard let self else { return UIViewController() }
            return self.stepDetail(messageId: step.messageId, call: step.call)
        }
        stepsSheet = list
        stepsSheetMessage = .some(nil)
        return list
    }

    private func refreshStepsSheet() {
        guard let sheet = stepsSheet, case .some(let message) = stepsSheetMessage else { return }
        sheet.update(turnSteps(endingAt: message))
    }

    // MARK: Generated images (§11.3)

    /// A good path that wouldn't load turns its row into the link row (one size change); the link's tap tries again.
    func imageFailed(path: String, messageId: String, retry: Bool) {
        if retry { guard failedImages.remove(path) != nil else { return } } else { guard failedImages.insert(path).inserted else { return } }
        chat?.activityRebuild(messageIds: [messageId])
    }

    // MARK: The step sheet (§12)

    func stepDetail(messageId: String, call: ToolCall) -> StepDetailViewController {
        let details = chat?.session as? ChatToolDetails
        let detail = details?.toolDetail(messageId: messageId, toolId: call.id)
        var source: StepOutputSource?
        if let ref = detail?.payloadRef, let live = chat?.session as? LiveChatSession {
            source = StepOutputSource(client: live.client, routeName: live.perfFeatures?.routeName ?? "hermes-hq-performance", ref: ref)
        }
        let page = StepDetailViewController(call: call, detail: detail, source: source)
        page.detailProvider = { [weak details] in details?.toolDetail(messageId: messageId, toolId: call.id) }
        if detail?.screenshot != nil, let live = chat?.session as? LiveChatSession {      // [screen] the step's screenshot
            let made = detail?.screenshot?.capturedAt ?? live.messages.first { $0.id == messageId }?.timestamp?.timeIntervalSince1970
            page.screenshotContext = .init(client: live.client, profile: live.profile, sessionId: live.readSessionId, completedAt: made)
        }
        openStepDetail = page
        return page
    }

    /// A step row or a bubble line: its sheet.
    func presentStep(messageId: String, call: ToolCall) {
        guard let chat else { return }
        let page = stepDetail(messageId: messageId, call: call)
        chat.present(ChatSheet.wrap(page, title: StepDetailViewController.title(call)), animated: true)
    }

    // MARK: The shelf (§4–§7)

    private func pieceView(_ kind: ShelfPieceKind) -> ShelfPieceView {
        shelf.piece(kind) {
            let body: UIView
            switch kind {
            case .goal: body = goalBody
            case .tasks: body = tasksBody
            case .subagents: body = subagentsBody
            case .previousTasks: body = previousBody
            case .background: body = backgroundBody     // [background]
            case .teammates: body = teammatesBody       // [v0.23.3]
            case .browser: body = UIView()          // [browser] a chip only: it opens the viewer
            case .phone: body = UIView()            // [phone-calls] a chip only: it opens the call sheet
            }
            let piece = ShelfPieceView(kind: kind, body: body)
            piece.onToggle = { [weak self] in self?.toggle(kind) }
            piece.header.accessibilityIdentifier = "chat.shelf.\(kind)"
            if kind == .goal {
                piece.header.showsMore = true
                piece.header.showsLeadingDot = true
                piece.addInteraction(UIContextMenuInteraction(delegate: self))
            }
            if kind == .previousTasks { piece.header.more.accessibilityLabel = "Previous Tasks Actions" }
            if kind == .subagents { wireSubagents() }
            if kind == .goal { wireGoal() }
            return piece
        }
    }

    /// [Mac AAA 2026-11-16] The helpers row's count: a queued helper was counted as running ("3 running" over a list
    /// with one Queued, beside the inspector's "2 working"). "2 running · 1 queued · 1 done".
    static func helperCounts(live: [SubagentStatus], done: Int) -> String {
        let queued = live.filter { $0 == .queued }.count
        let running = live.count - queued
        return [running > 0 ? "\(running) running" : nil, queued > 0 ? "\(queued) queued" : nil, done > 0 ? "\(done) done" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// [phone-calls] The folded pill is the call's own button: the call is its only current word, or the only thing
    /// that needs you.
    private var opensCallDirectly: Bool {
        phoneChip != nil && (shelf.summary.current.map(\.kind) == [.phone] || shelf.summary.singleAttentionKind == .phone)
    }

    private func toggle(_ kind: ShelfPieceKind) {
        if kind == .browser { onBrowserChip?(); return }    // [browser]
        if kind == .phone { onPhoneChip?(); return }        // [phone-calls]
        acknowledgeOpenHelperFailure()
        subagentsBody.endEditing(true)
        openPieces = openPieces.contains(kind) ? [] : [kind]
        updateShelf(animated: true)
    }

    private func hideKey(_ goal: GoalSnapshot) -> String {
        "\(chat?.session.profile ?? "")|goal|\(goal.title)|\(goal.createdAt ?? 0)"
    }

    private func hideKey(_ todos: [TodoItem]) -> String {
        "\(chat?.session.profile ?? "")|tasks|" + todos.map { "\($0.id):\($0.status.rawValue):\($0.content)" }.joined(separator: "\n")
    }

    /// Hide: a done goal or a finished Previous tasks list leaves the shelf for good (this run of the app).
    private func hide(_ key: String, _ kind: ShelfPieceKind) {
        Haptics.play(.selection)
        Self.hiddenPieces.insert(key)
        openPieces.remove(kind)
        updateShelf(animated: true)
    }

    func updateShelf(animated: Bool) {
        guard installed, let chat, let p = provider else { return }
        let a = p.activity
        // A reply can finish before its helpers or commands. Count them even when the transcript already
        // shows them inline and they won't get a separate shelf entry.
        if let face = chat.titleAccessoryView as? HeadView, face.moodProfile == chat.session.profile {
            face.chatHasLiveWork = chat.session.isRunning || (chat.session as? ChatExternalWork)?.externalWorking == true
                || a.hasLiveSubagents || !backgroundTasks.isEmpty
        }
        rememberHelpers(a)
        let hasHelpers = !a.subagents.isEmpty || !a.liveSubagents.isEmpty || !a.unreadHelperFailures.isEmpty || !unreadHelperFailures.isEmpty
        var coveredHelpers: Set<String> = []
        if hasHelpers {
            let input = chat.input()
            let plan = input.streamingHelpers ?? HelperStatusRows.Plan(input)
            trackedHelperAnchorRowIDs = plan.latestHelperAnchorRowIDs(messages: input.messages)
            let visible: Set<String>?
            if chat.view.window != nil {
                let ids = Set(chat.tableView.visibleCells.compactMap { ($0 as? ChatBaseCell)?.rowId })
                visible = ids.isEmpty ? nil : ids
            } else {
                visible = nil
            }
            lastVisibleHelperAnchors = visible.map { trackedHelperAnchorRowIDs.intersection($0) } ?? trackedHelperAnchorRowIDs
            coveredHelpers = plan.shelfCoveredIDs(visibleRowIDs: visible, messages: input.messages)
            // Keep live helpers on the shelf while the user has the Helpers detail open (reading or steering).
            if openPieces.contains(.subagents) {
                for child in a.liveSubagents { coveredHelpers.remove(child.id) }
            }
        } else {
            trackedHelperAnchorRowIDs = []
            lastVisibleHelperAnchors = []
        }
        let now = Date().timeIntervalSince1970
        let idle = !chat.session.isRunning
        var goal = a.control.capability == .unsupported ? nil : a.goal
        if let g = goal, g.status == .done, Self.hiddenPieces.contains(hideKey(g)) { goal = nil }
        let live = a.liveSubagents.filter { !coveredHelpers.contains($0.id) }
        // The card lists this turn's helpers, finished ones too (with their results), while any runs; once all are done
        // it stays while you have one open, until you fold it or the next message clears them. A finished child only
        // keeps its Steer row while words you typed to it are still in the field.
        if p.activityStore != nil {
            unreadHelperFailures = Dictionary(a.unreadHelperFailures.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        } else {
            for child in a.unreadHelperFailures where !readHelperFailures.contains(child.id) {
                unreadHelperFailures[child.id] = child
            }
            for child in a.subagents {
                if child.status == .failed && !readHelperFailures.contains(child.id) {
                    unreadHelperFailures[child.id] = child
                } else {
                    unreadHelperFailures.removeValue(forKey: child.id)
                }
            }
        }
        var turn = a.subagents.filter { !coveredHelpers.contains($0.id) && ($0.isLive || !$0.isDelegateStandIn || $0.status == .failed) }
        let rosterIds = Set(turn.map(\.id))
        turn += unreadHelperFailures.values.filter { !rosterIds.contains($0.id) && !coveredHelpers.contains($0.id) }.sorted { $0.id < $1.id }
        let keepOpen = openPieces.contains(.subagents) && selectedSubagent.map { id in turn.contains { $0.id == id } } == true
        let unreadFailures = turn.filter { unreadHelperFailures[$0.id] != nil }
        var shown = !live.isEmpty || keepOpen ? turn : unreadFailures
        var ended: String?
        if let sel = selectedSubagent {
            if let child = turn.first(where: { $0.id == sel }) {
                if child.isLive {
                    announcedEnd = nil
                } else {
                    if openPieces.contains(.subagents), announcedEnd != sel, selectedSnapshot?.isLive == true {
                        announcedEnd = sel
                        HQAnnounce.say("Helper finished")   // [updates] helpers, as the work line says (owner, 2026-10-28)
                    }
                    if !(steerDrafts[sel] ?? "").isEmpty { ended = sel }
                }
                selectedSnapshot = child
            } else if subagentsBody.isEditingSteer, !(steerDrafts[sel] ?? "").isEmpty,
                      var child = selectedSnapshot.flatMap({ $0.id == sel ? $0 : nil }) {
                // Cleared from the roster while you were typing to it: kept, finished, until the field lets go.
                if child.isLive { child.status = .completed }
                shown.append(child)
                ended = sel
            }
        }
        let previousShown = idle && a.liveTodos == nil && !a.retainedTodos.isEmpty
            && !Self.hiddenPieces.contains(hideKey(a.retainedTodos))
        let visibleTeammates = TeammateWaitsStore.shared.visible(teammateWaits, now: now)
        lastVisibleTeammates = visibleTeammates
        let teammateSummary = TeammateWaitsSummary(visibleTeammates)
        var present: Set<ShelfPieceKind> = []
        if goal != nil { present.insert(.goal) }
        if a.liveTodos != nil { present.insert(.tasks) }
        if !shown.isEmpty { present.insert(.subagents) }
        if previousShown { present.insert(.previousTasks) }
        if !backgroundTasks.isEmpty { present.insert(.background) }   // [background]
        if !visibleTeammates.isEmpty { present.insert(.teammates) }   // [v0.23.3]
        if browserChip != nil { present.insert(.browser) }      // [browser]
        if phoneChip != nil { present.insert(.phone) }          // [phone-calls]
        // New categories never open the overview or a detail. Their independent lifetimes are unchanged.
        openPieces.formIntersection(present)
        if present.isEmpty && idle { shelf.expanded = false }

        if let goal {
            let piece = pieceView(.goal)
            // A row: "Goal" on the left, its state and turn on the right ("Active · Turn 3/20").
            let state = ControlRules.chipWords(goal)
            let value = state.hasPrefix("Goal ") ? String(state.dropFirst(5)) : state
            piece.header.set(words: "Goal", value: value.prefix(1).uppercased() + value.dropFirst(), spoken: state, spinner: nil)
            piece.header.leadingDot.backgroundColor = {
                switch ControlRules.tone(goal) {
                case .blocked: return ChatPalette.red
                case .done: return ChatPalette.label2
                case .active: return ChatPalette.green
                case .waiting: return ChatPalette.orange
                }
            }()
            piece.header.more.menu = goalMenu(goal, entry: a.control)
            goalBody.update(goal, entry: a.control)
        }
        if let todos = a.liveTodos {
            let piece = pieceView(.tasks)
            let spinning = !idle && todos.contains { $0.status == .inProgress }
            let done = todos.filter { $0.status == .completed }.count
            piece.header.set(words: "Tasks", value: "\(done)/\(todos.count)", spoken: TodoRules.chipWords(todos, previous: false),
                             spinner: spinning ? ChatPalette.label2 : nil)
            tasksBody.update(todos, historical: false)
        }
        if !shown.isEmpty {
            let piece = pieceView(.subagents)
            let done = shown.count - live.count
            if live.isEmpty {
                let failed = unreadFailures.count
                piece.header.set(words: shown.count == 1 ? "Helper" : "Helpers",
                                 value: failed > 0 ? "\(failed) failed" : "\(shown.count) finished",
                                 spoken: shown.count == 1 ? "Helper finished" : "Helpers finished", spinner: nil)
            } else {
                let words = SubagentRules.chipWords(liveCount: live.count)
                piece.header.set(words: live.count == 1 && done == 0 ? "Helper" : "Helpers",
                                 value: Self.helperCounts(live: live.map(\.status), done: done),
                                 spoken: done > 0 ? "\(words) · \(done) done" : words,
                                 spinner: GlyphFrames.purple)
            }
            if let sel = selectedSubagent, !shown.contains(where: { $0.id == sel }) { selectedSubagent = nil }
            // Wide (the Mac, iPad): the list and a page side by side, so one is always open (a running one first).
            let wide = shelfWidth >= SubagentsBody.wideWidth
            if wide, openPieces.contains(.subagents), selectedSubagent == nil {
                selectedSubagent = (live.first ?? shown.first)?.id
                selectedSnapshot = shown.first { $0.id == selectedSubagent }
            }
            subagentsBody.update(children: shown, selected: selectedSubagent,
                                 tail: selectedSubagent.flatMap { a.tails[$0] },
                                 draft: selectedSubagent.flatMap { steerDrafts[$0] } ?? "",
                                 feedback: ended != nil ? .init(text: "This helper finished", isError: false)
                                     : selectedSubagent.flatMap { steerFeedback[$0] },
                                 busy: ended != nil || (selectedSubagent.map { steerBusy.contains($0) } ?? false),
                                 wide: wide, width: shelfWidth - dp(12), now: now)
        }
        if !backgroundTasks.isEmpty {                           // [background]
            let piece = pieceView(.background)
            piece.header.set(words: "Background", value: "\(backgroundTasks.count) running",
                             spoken: BackgroundProcess.chipWords(backgroundTasks) ?? "Background task", spinner: ChatPalette.label2)
            if let sel = selectedBackground, !backgroundTasks.contains(where: { $0.id == sel }) { selectedBackground = nil }
            let wide = shelfWidth >= BackgroundTasksBody.wideWidth
            if wide, openPieces.contains(.background), selectedBackground == nil {
                selectedBackground = backgroundTasks.first?.id
            }
            backgroundBody.update(backgroundTasks, selected: selectedBackground, stopping: backgroundStopping,
                                  timing: backgroundTiming, wide: wide, width: shelfWidth - dp(12), now: now)
        } else {
            selectedBackground = nil
        }
        if !visibleTeammates.isEmpty {                          // [v0.23.3]
            let piece = pieceView(.teammates)
            piece.header.set(words: "Waiting on teammates", value: teammateSummary.overviewValue,
                             spoken: teammateSummary.accessibilityWords,
                             spinner: teammateSummary.isWorking ? ChatPalette.label2 : nil)
            piece.header.showsMore = true
            piece.header.more.accessibilityLabel = "Teammates Actions"
            let currentWaits = visibleTeammates
            piece.header.more.menu = UIMenu(children: [
                UIAction(title: currentWaits.count == 1 ? "Dismiss" : "Dismiss All",
                         image: UIImage(systemName: "eye.slash")) { [weak self] _ in
                    Haptics.play(.selection)
                    self?.dismissAllTeammates(currentWaits)
                },
            ])
            let bots = M2Wiring.model?.bots ?? []
            teammatesBody.update(visibleTeammates, displayName: { target in
                bots.first(where: { $0.id == target })?.name
                    ?? bots.first(where: { $0.id.caseInsensitiveCompare(target) == .orderedSame })?.name
                    ?? BotDeliveryRow.fallbackDisplayName(for: target)
            }, now: now)
        }
        if present.contains(.previousTasks) {
            let piece = pieceView(.previousTasks)
            let done = a.retainedTodos.filter { $0.status == .completed }.count
            piece.header.set(words: "Previous tasks", value: "\(done)/\(a.retainedTodos.count)",
                             spoken: TodoRules.chipWords(a.retainedTodos, previous: true), spinner: nil)
            previousBody.update(a.retainedTodos, historical: true)
            // A list with nothing left to do can be put away (here only; nothing is sent).
            let finished = a.retainedTodos.allSatisfy { $0.status == .completed || $0.status == .cancelled }
            piece.header.showsMore = finished
            let key = hideKey(a.retainedTodos)
            piece.header.more.menu = finished ? UIMenu(children: [
                UIAction(title: "Hide Previous Tasks", image: UIImage(systemName: "eye.slash")) { [weak self] _ in self?.hide(key, .previousTasks) },
            ]) : nil
        }
        if let chip = browserChip {                             // [browser]
            let piece = pieceView(.browser)
            piece.header.leadingIcon.image = UIImage(systemName: chip.asking ? "exclamationmark.circle.fill" : "safari")
            piece.header.leadingIcon.tintColor = chip.asking ? ChatPalette.orange : ChatPalette.label2
            piece.header.leadingIcon.isHidden = false
            piece.header.set(words: chip.words, spinner: nil)
            piece.header.accessibilityHint = "Opens the bot’s browser"
            piece.header.accessibilityValue = nil
        }
        if let chip = phoneChip {                               // [phone-calls]
            let piece = pieceView(.phone)
            piece.header.leadingIcon.image = UIImage(systemName: chip.asking ? "exclamationmark.circle.fill" : "phone.fill")
            piece.header.leadingIcon.tintColor = chip.asking ? PhoneCardColors.attention : ChatPalette.green
            piece.header.leadingIcon.isHidden = false
            piece.header.set(words: chip.words, spinner: nil)
            piece.header.accessibilityHint = "Opens the call"
            piece.header.accessibilityValue = nil
        }
        shelf.summary = ActivityPill(entries: present.map { kind in
            let piece = pieceView(kind)
            // The pill's own short words for each category; the row's title and value are for the overview.
            var words = piece.header.label.text ?? "Activity"
            var accessibilityWords = piece.header.spokenWords
            var running = piece.header.spinner != nil
            var attention = false
            var historical = false
            switch kind {
            case .background:
                words = "\(backgroundTasks.count) background"
                accessibilityWords = words
            case .teammates:
                attention = teammateSummary.needsAttention
                running = teammateSummary.isWorking
                words = teammateSummary.pillWords
                accessibilityWords = teammateSummary.accessibilityWords
            case .subagents:
                words = live.isEmpty ? "Helpers finished" : "\(live.count) \(live.count == 1 ? "helper" : "helpers")"
                historical = live.isEmpty
                if !unreadFailures.isEmpty {
                    attention = true
                    words = "\(unreadFailures.count) \(unreadFailures.count == 1 ? "helper" : "helpers") failed"
                    accessibilityWords = words + ", " + accessibilityWords
                }
            case .goal:
                if let goal {
                    words = ControlRules.chipWords(goal).components(separatedBy: " · ").first ?? "Goal"
                    historical = goal.status == .done
                    attention = ControlRules.tone(goal) == .blocked || ControlRules.tone(goal) == .waiting
                    if attention { words = ControlRules.tone(goal) == .blocked ? "Goal blocked" : "Goal waiting" }
                    if let error = a.control.actionError {
                        attention = true
                        words = "Goal needs attention"
                        accessibilityWords += ", " + error
                    }
                    running = !idle && goal.status == .active && !attention
                }
            case .browser:
                attention = browserChip?.asking == true
                if attention { words = "Browser needs you" }
                running = !idle && !attention
            case .phone:
                // [phone-calls] A call outlives the reply that started it, so it shows with the chat idle too.
                attention = phoneChip?.asking == true
                words = phoneChip?.words ?? "On a call"
                running = !attention
            case .tasks:
                words = TodoRules.chipWords(a.liveTodos ?? [], previous: false)
                historical = a.liveTodos?.allSatisfy { $0.status == .completed || $0.status == .cancelled } == true
            case .previousTasks:
                words = TodoRules.chipWords(a.retainedTodos, previous: false)
                historical = a.retainedTodos.allSatisfy { $0.status == .completed || $0.status == .cancelled }
            }
            return .init(kind: kind, words: words, isRunning: running, needsAttention: attention,
                         accessibilityWords: accessibilityWords, isHistorical: historical)
        }, parentIsRunning: p.statusIsWorking)
        shelf.summaryIcon = opensCallDirectly   // [phone-calls]
            ? (phoneChip?.asking == true ? "exclamationmark" : "phone.fill",
               phoneChip?.asking == true ? PhoneCardColors.attention : ChatPalette.green) : nil
        if !shelf.summary.shouldShow(keepingDetailsOpen: shelf.expanded && !openPieces.isEmpty) {
            present.removeAll()
            openPieces.removeAll()
            shelf.summary.entries.removeAll()
            shelf.expanded = false
        }
        // Timers tick while the chat is attached and the subagents, background, or teammates card is open.
        let subagentsOpen = openPieces.contains(.subagents) && present.contains(.subagents)
        let backgroundOpen = openPieces.contains(.background) && present.contains(.background)
        let teammatesOpen = openPieces.contains(.teammates) && present.contains(.teammates)
        if attached && (subagentsOpen || backgroundOpen || teammatesOpen) {
            ActivityClock.shared.subscribe(self) { [weak self] in
                guard let self else { return }
                let now = Date().timeIntervalSince1970
                if self.openPieces.contains(.subagents) { self.subagentsBody.tick(now: now) }
                if self.openPieces.contains(.background) { self.backgroundBody.tick(now: now) }
                if self.openPieces.contains(.teammates) { self.teammatesBody.tick(now: now) }
            }
        } else {
            ActivityClock.shared.unsubscribe(self)
        }
        layoutShelf(present: present, animated: animated)
        updateHelpersPanel()
        refreshHelperStatusSheet()
        // A child that ended takes its open detail with it: the tail read stops too (§4.4).
        reportVisibility()
    }

    private func layoutShelf(present: Set<ShelfPieceKind>, animated: Bool) {
        guard let chat, let view = chat.view else { return }
        shelf.setNeedsLayout()          // words may have changed (a chip's width)
        let motion = animated && view.window != nil && chat.shelfMayAnimate && !HQMotion.reduced
        for kind in ShelfPieceKind.allCases {
            guard let piece = shelf.pieces[kind] else { continue }
            let show = present.contains(kind)
            if show {
                piece.setOpen(openPieces.contains(kind), animated: false)
                piece.setPresent(true, animated: false)
            } else if piece.isPresent {
                piece.setOpen(false, animated: false)
                piece.setPresent(false, animated: false)
            }
        }
        shelf.maxCardHeight = maxCardHeight()
        shelf.maxHeight = shelfRoom()
        let width = shelfWidth
        let height = shelf.height(for: width)
        let changed = abs((shelfHeight?.constant ?? 0) - height) > 0.25
        #if DEBUG
        if changed { motionProbe?.note("shelf \(shelfHeight?.constant ?? 0) → \(height) present=\(present.map(\.rawValue).sorted())") }
        #endif
        setShelfConstant(height)
        updateJumpButton(shelfHeight: height)
        let apply = {
            self.shelfChanging = true
            self.shelf.setNeedsLayout()
            view.layoutIfNeeded()
            self.shelf.layoutIfNeeded()
            self.shelfChanging = false
        }
        if motion && changed {
            let spring = UISpringTimingParameters(dampingRatio: 1)
            let animator = UIViewPropertyAnimator(duration: HQMotion.move, timingParameters: spring)   // motion-ok: `motion` is false under Reduce Motion
            animator.addAnimations(apply)
            animator.startAnimation()
        } else if changed {
            UIView.performWithoutAnimation(apply)
        } else {
            // Counts and elapsed times do not restart a shelf spring on every poll.
            UIView.performWithoutAnimation { shelf.layoutIfNeeded() }
        }
    }

    /// The shelf's width: the chat's, less the composer row's side inset on each side.
    private var shelfWidth: CGFloat { max(0, (chat?.view.bounds.width ?? 0) - 2 * sideInset) }

    /// The composer row's side inset changed (the keyboard came or went): the shelf follows it, in the same pass.
    func setSideInset(_ side: CGFloat) {
        guard installed, abs(side - sideInset) > 0.25 else { return }
        sideInset = side
        shelfSides.forEach { $0.constant = side }
        let height = shelf.height(for: shelfWidth)
        if abs((shelfHeight?.constant ?? 0) - height) > 0.25 {
            setShelfConstant(height)
            updateJumpButton(shelfHeight: height)
        }
        shelf.setNeedsLayout()
    }

    /// The most the shelf may take: from what it sits on up to 6 pt under the status line, less a strip of transcript
    /// that stays in sight (opened cards give way to it first; folded chips never shrink).
    private func shelfRoom() -> CGFloat {
        guard let view = chat?.view else { return .greatestFiniteMagnitude }
        guard let base = shelfBase, base.frame.maxY > 0 else { return .greatestFiniteMagnitude }
        let limit = view.safeAreaInsets.top - dp(4) + ChatMetrics.statusLineHeight + dp(6) + Self.minTranscript
        return max(0, base.frame.minY + shelfFootConstant - limit)
    }

    /// About three lines of the transcript's text (at most 160 pt): with several live pieces, large text or the keyboard
    /// up, the shelf never covers the whole chat.
    private static var minTranscript: CGFloat {
        min(160, (HQFont.preferred(.body).lineHeight * 3).rounded(.up) + 16)
    }

    /// 40 % of the chat's visible height; 60 % with a child's detail open and the keyboard down (§4.1). The Steer field
    /// focused counts as the keyboard up, except on the Mac, which has no keyboard to come up: there the card kept
    /// folding to 40 % under the pointer the moment its Steer field was clicked (stress test 2026-10-31).
    private func maxCardHeight() -> CGFloat {
        guard let chat, let view = chat.view else { return 200 }
        let top = view.safeAreaInsets.top + ChatMetrics.statusLineHeight
        let visible = max(200, chat.composer.frame.minY - top)
        let keyboardUp = view.keyboardLayoutGuide.layoutFrame.height > view.safeAreaInsets.bottom + dp(20)
            || (subagentsBody.isEditingSteer && !DeviceWord.isMac)
        let detailOpen = (openPieces.contains(.subagents) && selectedSubagent != nil)
            || (openPieces.contains(.background) && selectedBackground != nil)
        // Wide (the Mac, iPad) has the room: the list and its page take up to 70 %.
        let open: CGFloat = shelfWidth >= SubagentsBody.wideWidth ? 0.7 : 0.6
        return (visible * (detailOpen && !keyboardUp ? open : 0.4)).rounded()
    }

    /// Every layout pass of the chat (the keyboard's included): an opened card's cap follows the room left, in the same
    /// pass, so the card shrinks with the keyboard's own animation instead of ending under the bar and snapping later.
    func layoutChanged() {
        // UX study #230: folded chips follow the room too (they keep to one line, then scroll).
        guard installed, !inLayoutChange, let chat else { return }
        placeShelfFoot()                 // [tasks-first] the composer moved under a task's view: the shelf follows
        guard shelf.hasActivity else { return }
        let cap = maxCardHeight(), room = shelfRoom()
        guard abs(cap - shelf.maxCardHeight) > 0.5 || abs(room - shelf.maxHeight) > 0.5 else { return }
        inLayoutChange = true
        defer { inLayoutChange = false }
        shelf.maxCardHeight = cap
        shelf.maxHeight = room
        let height = shelf.height(for: shelfWidth)
        guard abs((shelfHeight?.constant ?? 0) - height) > 0.25 else { shelf.setNeedsLayout(); shelf.layoutIfNeeded(); return }
        setShelfConstant(height)
        updateJumpButton(shelfHeight: height)
        shelfChanging = true
        chat.view.layoutIfNeeded()
        shelf.layoutIfNeeded()
        shelfChanging = false
        revealSteerRow()
    }

    /// Current shelf height constraint constant, gap above its base, and horizontal width for jump button placement.
    var shelfHeightValue: CGFloat { shelfHeight?.constant ?? 0 }
    var currentShelfGap: CGFloat { shelfGap }
    var currentShelfWidth: CGFloat { shelfWidth }

    private func updateJumpButton(shelfHeight: CGFloat) {
        placeShelfFoot()
        chat?.placeJumpButton()
    }

    /// [tasks-first] Owner 2026-11-23 ("This looks a little high"): over a task's or goal's view the chat's own message
    /// box stands aside (alpha 0, still laid out) and the view's one-line box (`TaskMessageLine`, shorter) sits at the
    /// composer's foot. The shelf stood on the hidden box and the queue card, so a chip like "Browsing example.com"
    /// floated about 50 pt over the visible box, across the page's last lines. While covered it stands on the cover's
    /// own box (`coverFootHeight` over the composer's foot) instead.
    private var shelfFootConstant: CGFloat {
        guard let chat, chat.transcriptCovered, let base = shelfBase, base.superview != nil, chat.composer.frame.maxY > 0 else { return -shelfGap }
        let baseTop = base.convert(base.bounds, to: chat.view).minY
        let floor = chat.composer.frame.maxY - chat.coverFootHeight
        return -shelfGap + max(0, floor - baseTop)
    }

    private func placeShelfFoot() {
        let foot = shelfFootConstant
        if abs((shelfBottom?.constant ?? 0) - foot) > 0.25 { shelfBottom?.constant = foot }
    }

    /// The shelf's height constraint, and what it takes over the box it stands on (`ChatViewController.onShelfRoom`).
    private func setShelfConstant(_ height: CGFloat) {
        shelfHeight?.constant = height
        let room = height > 0.5 ? (height + shelfGap).rounded(.up) : 0
        if abs(room - lastShelfRoom) > 0.5 {
            lastShelfRoom = room
            chat?.onShelfRoom?(room)
        }
    }
    /// What the shelf takes over its box now (0 with no chips).
    private(set) var lastShelfRoom: CGFloat = 0

    /// The chat's transcript was covered or uncovered (a task's or goal's view), or the cover's box changed height.
    func coverChanged() {
        guard installed else { return }
        placeShelfFoot()
    }

    /// The shelf's foot over what it sits on. [Mac AAA 2026-11-17] On the Mac the pill's glass (5 pt inside its 44 pt
    /// tap area) and an opened card both stand 8 pt clear of the message box, as the Commands panel and the arrow do:
    /// the pill stood 10 pt over the box and the arrow 15.
    private var shelfGap: CGFloat {
        guard DeviceWord.isMac else { return ActivityShelfView.gap }
        return ChatMetrics.macFloatGap - (shelf.expanded ? 0 : ActivityShelfView.pillMargin)
    }

    /// While the Steer field is focused, the card (shrunk to its keyboard cap) keeps the Steer row in sight inside its
    /// one scroller; called in the layout pass that shrinks it, so the scroll rides the keyboard's animation.
    private func revealSteerRow() {
        guard subagentsBody.isEditingSteer, let piece = shelf.pieces[.subagents], piece.isOpen else { return }
        piece.layoutIfNeeded()              // the scroller's frame follows the card's new height first
        piece.scroll.layoutIfNeeded()
        guard let row = subagentsBody.steerRowFrame(in: piece.scroll) else { return }
        let scroll = piece.scroll
        let visible = scroll.bounds.height
        let top = row.minY - 8, bottom = row.maxY + 8
        var y = scroll.contentOffset.y
        if bottom > y + visible { y = bottom - visible }
        if top < y { y = top }
        y = max(0, min(y, scroll.contentSize.height - visible))
        if abs(y - scroll.contentOffset.y) > 0.5 { scroll.contentOffset.y = y }
        #if DEBUG
        motionProbe?.note("steer row \(row) scroll bounds=\(piece.scroll.bounds) content=\(piece.scroll.contentSize) piece=\(piece.bounds)")
        #endif
    }

    /// A tapped background job's row or detail back row comes into sight inside the card's scroller.
    private func revealSelectedBackground() {
        guard let piece = shelf.pieces[.background], piece.isOpen else { return }
        piece.layoutIfNeeded()
        piece.scroll.layoutIfNeeded()
        guard let frame = backgroundBody.selectedFrame(in: piece.scroll) else { return }
        let scroll = piece.scroll
        let visible = scroll.bounds.height
        var y = scroll.contentOffset.y
        if frame.maxY + dp(8) > y + visible { y = frame.maxY + dp(8) - visible }
        if frame.minY - dp(8) < y { y = frame.minY - dp(8) }
        y = max(0, min(y, scroll.contentSize.height - visible))
        if abs(y - scroll.contentOffset.y) > 0.5 { scroll.setContentOffset(CGPoint(x: 0, y: y), animated: !HQMotion.reduced) }
    }

    /// A tapped child's row and its detail (right under it) come into sight inside the card's one scroller: the row's
    /// top first, then as much of the detail as fits.
    private func revealSelectedChild() {
        guard let piece = shelf.pieces[.subagents], piece.isOpen else { return }
        piece.layoutIfNeeded()
        piece.scroll.layoutIfNeeded()
        guard let frame = subagentsBody.selectedFrame(in: piece.scroll) else { return }
        let scroll = piece.scroll
        let visible = scroll.bounds.height
        var y = scroll.contentOffset.y
        if frame.maxY + dp(8) > y + visible { y = frame.maxY + dp(8) - visible }
        if frame.minY - dp(8) < y { y = frame.minY - dp(8) }
        y = max(0, min(y, scroll.contentSize.height - visible))
        if abs(y - scroll.contentOffset.y) > 0.5 { scroll.setContentOffset(CGPoint(x: 0, y: y), animated: !HQMotion.reduced) }
    }

    /// The topmost dock piece (for the transcript's inset and the placeholder).
    func dockTop(base: CGFloat) -> CGFloat {
        guard (shelfHeight?.constant ?? 0) > 0 else { return base }
        // [pill-card-floats] Owner 2026-11-18 (Mac, the card open: "a bar of black all the way, full width behind them.
        // That bar of black needs to go away"): the opened card lifted the transcript by its whole height, leaving an
        // empty band across the chat under the newest message. On the Mac the card floats over the rows as the folded
        // pill does when they scroll; only the folded pill's room is kept, so the newest message never sits under it.
        if DeviceWord.isMac, shelf.expanded {
            return min(base, shelf.frame.maxY - shelf.foldedHeight)
        }
        return min(base, shelf.frame.minY)
    }

    // MARK: The inspector's Helpers tab (Mac)

    private func rememberHelpers(_ activity: ChatActivity) {
        for child in activity.subagents where child.status.isTerminal {
            retainedHelpers[child.id] = child
        }
        for child in activity.unreadHelperFailures where child.status.isTerminal {
            retainedHelpers[child.id] = child
        }
        retainedHelperTails.merge(activity.tails) { _, latest in latest }
    }

    /// The request's one status line opens every batch, with the same controls and drafts as the shelf/inspector.
    func presentHelpers(requestID: String) {
        guard let chat,
              let group = HelperStatusRows.Plan(chat.input()).group(requestID: requestID),
              chat.presentedViewController == nil else { return }
        Haptics.play(.selection)
        chat.view.endEditing(true)
        let page = HelperStatusSheetViewController(reports: chat.helperReportsPage(group.opened))
        helperStatusSheet = page
        helperRequestID = requestID
        helperSheetSelected = nil
        page.body.onSelect = { [weak self] id in
            guard let self else { return }
            if id != self.helperSheetSelected { self.acknowledgeHelperFailure(self.helperSheetSelected) }
            self.helperSheetSelected = id
            self.refreshHelperStatusSheet()
            self.reportVisibility()
        }
        page.body.onDraftChange = { [weak self] id, text in self?.steerDrafts[id] = text }
        page.body.onSteer = { [weak self] id, text in self?.steer(id, text) }
        page.body.onStop = { [weak self] id in self?.stopChild(id) }
        page.onLayout = { [weak self] in self?.refreshHelperStatusSheet() }
        page.onVisibilityChange = { [weak self, weak page] in
            guard let self else { return }
            if page?.isVisible != true { self.acknowledgeHelperFailure(self.helperSheetSelected) }
            self.reportVisibility()
        }
        page.loadViewIfNeeded()
        refreshHelperStatusSheet()
        chat.present(ChatSheet.wrap(page, title: "Helpers"), animated: true)
    }

    private func refreshHelperStatusSheet() {
        guard let chat, let page = helperStatusSheet, let requestID = helperRequestID,
              let group = HelperStatusRows.Plan(chat.input()).group(requestID: requestID) else { return }
        if let selected = helperSheetSelected, !group.helpers.contains(where: { $0.id == selected }) {
            acknowledgeHelperFailure(selected)
            helperSheetSelected = nil
        }
        let selected = helperSheetSelected
        let native = selected.flatMap { id in provider?.activity.subagents.first { $0.id == id && !$0.isDelegateStandIn } }
        let draft = selected.flatMap { steerDrafts[$0] } ?? ""
        let feedback = selected.flatMap { steerFeedback[$0] }
        let busy = selected.map { steerBusy.contains($0) } ?? false
        let tail = selected.flatMap { provider?.activity.tails[$0] ?? retainedHelperTails[$0] }
        let width = max(240, page.view.bounds.width - dp(32))
        page.update(title: group.title, reports: group.opened)
        page.body.update(children: group.helpers, selected: selected, tail: tail, draft: draft, feedback: feedback,
                         busy: busy, wide: false, width: width, now: Date().timeIntervalSince1970)
        // Cached or reconstructed rows have no controllable live gateway child. Their reports remain available.
        let canControl = native?.isLive == true && provider?.activityStore != nil
        for case let detail as SubagentDetailView in page.body.allSubviews {
            detail.field.isEnabled = canControl
            detail.send.isEnabled = canControl && !busy && !(detail.field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            detail.stop.isEnabled = canControl && !busy
        }
    }

    private func acknowledgeHelperFailure(_ id: String?) {
        guard let id, unreadHelperFailures[id] != nil || provider?.activity.unreadHelperFailures.contains(where: { $0.id == id }) == true else { return }
        if let p = provider, let store = p.activityStore, let rid = p.activityRuntimeId ?? p.activity.runtimeId {
            store.acknowledgeHelperFailure(runtimeId: rid, subagentId: id)
        } else {
            readHelperFailures.insert(id)
        }
        unreadHelperFailures.removeValue(forKey: id)
    }

    /// [mac-layout] Owner 2026-11-03 (the Mac layout study): the chat's helpers in the inspector, this turn's, finished
    /// ones too, as the card above the composer lists them: the list, then a helper's page (Steer, Stop, its steps).
    private weak var helpersPanel: HelpersPanelController?
    private var panelSelected: String?

    func makeHelpersPanel() -> UIViewController {
        let panel = HelpersPanelController()
        panel.body.onSelect = { [weak self] id in
            guard let self else { return }
            self.panelSelected = id
            self.updateHelpersPanel()
            self.reportVisibility()
        }
        panel.body.onDraftChange = { [weak self] id, text in self?.steerDrafts[id] = text }
        panel.body.onSteer = { [weak self] id, text in self?.steer(id, text) }
        panel.body.onStop = { [weak self] id in self?.stopChild(id) }
        panel.onShown = { [weak self] in self?.reportVisibility() }
        helpersPanel = panel
        #if DEBUG
        if let id = UserDefaults.standard.string(forKey: "HQDemoHelperOpen") { panelSelected = id }   // shots
        #endif
        updateHelpersPanel()
        return panel
    }

    private func updateHelpersPanel() {
        guard let panel = helpersPanel, let p = provider else { return }
        let helpers = p.activity.subagents.filter { $0.isLive || !$0.isDelegateStandIn }
        if let sel = panelSelected, !helpers.contains(where: { $0.id == sel }) { panelSelected = nil }
        let sel = panelSelected
        let draft = sel.flatMap { steerDrafts[$0] } ?? ""
        let feedback = sel.flatMap { steerFeedback[$0] }
        let busy = sel.map { steerBusy.contains($0) } ?? false
        let tail = sel.flatMap { p.activity.tails[$0] }
        panel.show(helpers.isEmpty ? nil : {
            panel.body.update(children: helpers, selected: sel, tail: tail, draft: draft, feedback: feedback, busy: busy,
                              wide: false, width: panel.view.bounds.width, now: Date().timeIntervalSince1970)
        })
    }

    // MARK: Subagents card (§4.1, §4.3)

    private func wireSubagents() {
        subagentsBody.onSelect = { [weak self] id in
            guard let self else { return }
            if id != self.selectedSubagent { self.acknowledgeOpenHelperFailure() }
            self.selectedSubagent = id
            self.updateShelf(animated: true)
            if id != nil { DispatchQueue.main.async { [weak self] in self?.revealSelectedChild() } }
        }
        subagentsBody.onDraftChange = { [weak self] id, text in self?.steerDrafts[id] = text }
        subagentsBody.onSteer = { [weak self] id, text in self?.steer(id, text) }
        subagentsBody.onStop = { [weak self] id in self?.stopChild(id) }
        // Focusing the Steer field lowers the card's cap to 40 % (the keyboard comes up with it; not on the Mac).
        subagentsBody.onEditingChange = { [weak self] in
            guard let self else { return }
            self.updateShelf(animated: true)
            if self.subagentsBody.isEditingSteer { DispatchQueue.main.async { [weak self] in self?.revealSteerRow() } }
        }
    }

    private func acknowledgeOpenHelperFailure() {
        guard openPieces.contains(.subagents), let id = selectedSubagent,
              unreadHelperFailures[id] != nil else { return }
        if let p = provider, let store = p.activityStore, let rid = p.activityRuntimeId ?? p.activity.runtimeId {
            store.acknowledgeHelperFailure(runtimeId: rid, subagentId: id)
        } else {
            readHelperFailures.insert(id)
        }
        unreadHelperFailures.removeValue(forKey: id)
    }

    private func steer(_ id: String, _ text: String) {
        guard let p = provider, let store = p.activityStore, let rid = p.activityRuntimeId else { return }
        steerBusy.insert(id)
        updateShelf(animated: false)
        Task { [weak self] in
            let outcome = await store.steer(runtimeId: rid, subagentId: id, text: text)
            guard let self else { return }
            self.steerBusy.remove(id)
            if outcome == .queued {
                self.steerDrafts[id] = ""
                self.subagentsBodyClearField()
                self.steerFeedback[id] = .init(text: "Queued for the next checkpoint", isError: false)
                Haptics.play(.success)
            } else {
                self.rejected(id)
            }
            self.updateShelf(animated: true)
        }
    }

    private func subagentsBodyClearField() {
        // The field clears after a queued steer (it keeps the draft otherwise).
        for case let detail as SubagentDetailView in subagentsBody.allSubviews { detail.field.text = ""; detail.refreshSend() }
        if let body = helpersPanel?.body {
            for case let detail as SubagentDetailView in body.allSubviews { detail.field.text = ""; detail.refreshSend() }
        }
        if let body = helperStatusSheet?.body {
            for case let detail as SubagentDetailView in body.allSubviews { detail.field.text = ""; detail.refreshSend() }
        }
    }

    private func stopChild(_ id: String) {
        guard let p = provider, let store = p.activityStore, let rid = p.activityRuntimeId else { return }
        steerBusy.insert(id)
        updateShelf(animated: false)
        Task { [weak self] in
            let found = await store.interrupt(runtimeId: rid, subagentId: id)
            guard let self else { return }
            self.steerBusy.remove(id)
            if found {
                self.steerFeedback[id] = .init(text: "Stop requested", isError: false)
            } else {
                self.rejected(id)
            }
            self.updateShelf(animated: true)
        }
    }

    private func rejected(_ id: String) {
        let words = "The helper didn’t accept your message."
        steerFeedback[id] = .init(text: words, isError: true)
        Haptics.play(.error)
        HQAnnounce.say(words)
    }

    // MARK: Goal card (§6.3, §6.4)

    private func wireGoal() {
        goalBody.onDetails = { [weak self] in self?.showGoalDetails() }
        goalBody.onAddCriterion = { [weak self] in self?.addCriterion() }
        goalBody.onClearCriteria = { [weak self] in
            self?.confirm(title: "Clear All Criteria?", message: "Every criterion is removed from this goal.",
                          action: "Clear All Criteria") { self?.run("subgoal.clear", [:]) }
        }
        goalBody.onRemoveCriterion = { [weak self] index in
            let subgoals = self?.provider?.activity.goal?.subgoals ?? []
            let text = index >= 1 && index <= subgoals.count ? subgoals[index - 1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let shown = text.count > 80 ? String(text.prefix(80)) + "…" : text
            self?.confirm(title: "Remove Criterion \(index)?",
                          message: shown.isEmpty ? "It is removed from this goal." : "“\(shown)” is removed from this goal.",
                          action: "Remove Criterion \(index)") { self?.run("subgoal.remove", ["index": .number(Double(index))]) }
        }
        goalBody.onDismissError = { [weak self] in
            guard let p = self?.provider, let rid = p.activityRuntimeId else { return }
            p.activityStore?.setControlError(runtimeId: rid, nil)
        }
    }

    private func goalMenu(_ goal: GoalSnapshot, entry: ControlEntry) -> UIMenu {
        let busy = entry.pendingAction != nil
        var items: [UIMenuElement] = []
        func item(_ title: String, _ symbol: String, destructive: Bool = false, _ handler: @escaping () -> Void) -> UIAction {
            let a = UIAction(title: title, image: UIImage(systemName: symbol), attributes: destructive ? [.destructive] : []) { _ in handler() }
            if busy { a.attributes.insert(.disabled) }
            return a
        }
        if ControlRules.hasDetails(goal) { items.append(item("View Details", "info.circle") { [weak self] in self?.showGoalDetails() }) }
        if goal.status != .done { items.append(item("Add Criterion", "plus") { [weak self] in self?.addCriterion() }) }
        if goal.waitBarrier != nil {
            items.append(item("Resume Now", "play") { [weak self] in self?.run("goal.unwait", [:]) })
            items.append(item("Pause Goal", "pause") { [weak self] in self?.run("goal.pause", [:]) })
        } else if goal.status == .active {
            items.append(item("Pause Goal", "pause") { [weak self] in self?.run("goal.pause", [:]) })
        } else if goal.status == .paused {
            items.append(item("Resume Goal", "play") { [weak self] in self?.run("goal.resume", [:]) })
        }
        if goal.status == .done {
            // A done goal can leave the shelf without clearing it on the gateway (here only, while the app runs).
            let key = hideKey(goal)
            items.append(UIAction(title: "Hide Goal", image: UIImage(systemName: "eye.slash")) { [weak self] _ in self?.hide(key, .goal) })
        }
        items.append(item("Clear Goal", "trash", destructive: true) { [weak self] in
            self?.confirm(title: "Clear Goal?", message: "The goal and its criteria are removed. This can’t be undone.",
                          action: "Clear Goal") { self?.run("goal.clear", [:]) }
        })
        return UIMenu(children: items)
    }

    private func showGoalDetails() {
        guard let chat, let goal = provider?.activity.goal else { return }
        chat.present(ChatSheet.wrap(GoalDetailsViewController(goal: goal), title: "Goal Details"), animated: true)
    }

    private func addCriterion() {
        guard let chat else { return }
        let alert = UIAlertController(title: "Add Criterion", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "Enter criterion text…"
            field.accessibilityIdentifier = "goal.criterion-field"
        }
        let add = UIAlertAction(title: "Add", style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return }
            self?.run("subgoal.add", ["text": .string(text)])
        }
        add.isEnabled = false
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(add)
        #if targetEnvironment(macCatalyst)
        alert.preferredAction = nil
        #else
        alert.preferredAction = add
        #endif
        if let field = alert.textFields?.first {
            field.addAction(UIAction { [weak field, weak add, weak alert] _ in
                let ok = !(field?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                add?.isEnabled = ok
                #if targetEnvironment(macCatalyst)
                alert?.preferredAction = ok ? add : nil
                #endif
            }, for: .editingChanged)
        }
        chat.present(alert, animated: true)
    }

    private func confirm(title: String, message: String, action: String, _ run: @escaping () -> Void) {
        guard let chat else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in run() })
        chat.present(alert, animated: true)
    }

    private func run(_ action: String, _ args: [String: JSONValue]) {
        guard let p = provider, let store = p.activityStore, let rid = p.activityRuntimeId else { return }
        Task { [weak self] in
            do {
                let dispatch = try await store.runControl(runtimeId: rid, action: action, args: args)
                guard let self, let chat = self.chat else { return }
                if dispatch.type == "send", let message = dispatch.message, !message.isEmpty {
                    let busy = chat.session.isRunning
                    p.sendHidden(message, display: dispatch.display)
                    if busy {
                        HQAnnounce.say("Goal resumed. It continues after the current reply.")
                    }
                }
                Haptics.play(.success)   // once the goal took it, as a steer
                HQAnnounce.say("Action succeeded")
            } catch {
                Haptics.play(.error)
            }
        }
    }
}

extension ChatActivityController: UIContextMenuInteractionDelegate {
    /// Long-press anywhere on the goal card: the same actions as its ⋯.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let p = provider, let goal = p.activity.goal, openPieces.contains(.goal) else { return nil }
        let menu = goalMenu(goal, entry: p.activity.control)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }
}

private extension UIView {
    var allSubviews: [UIView] { subviews + subviews.flatMap(\.allSubviews) }
}

// MARK: - Hooks the chat screen adopts

extension ChatViewController: ActivityCellDelegate, ChatCellMenuExtending {
    func activityCellOpenStep(rowId: String, call: ToolCall) {
        guard let row = activityRow(id: rowId) else { return }
        activity.presentStep(messageId: row.messageId, call: call)
    }

    func activityCellLoadImage(path: String, maxPixel: Int) async throws -> UIImage {
        if let cached = ActivityMedia.cachedThumbnail(path: path, maxPixel: maxPixel) { return cached }
        guard let live = session as? LiveChatSession else { throw CancellationError() }
        let image = try await ActivityMedia.loadImage(live.client, path, live.profile, live.readSessionId, maxPixel)
        ActivityMedia.keepThumbnail(image, path: path, maxPixel: maxPixel)
        return image
    }

    func activityCellOpenImage(_ image: UIImage, path: String, from view: UIView) {
        var full: (() async throws -> UIImage)?
        var context: MediaContext?
        if let live = session as? LiveChatSession {
            let client = live.client, profile = live.profile, sid = live.readSessionId
            full = { try await ActivityMedia.loadFull(client, path, profile, sid) }
            context = MediaContext(accountId: client.account.id, profile: profile, storedSessionId: sid)
        }
        ActivityMedia.present(from: view, image: image, path: path, context: context, loadFull: full)
    }

    func activityCellImageFailed(rowId: String, path: String, retry: Bool) {
        guard let messageId = activityRow(id: rowId)?.messageId else { return }
        activity.imageFailed(path: path, messageId: messageId, retry: retry)
    }

    func chatCellMenuItems(rowId: String) -> [UIMenuElement] {
        guard let messageId = activityRow(id: rowId)?.messageId, let item = activity.stepsMenuItem(forMessage: messageId) else { return [] }
        return [item]
    }

    /// [transcript] The files card, or a diff preview's own header: the same opener a bot's own `#file:` link uses
    /// (§12, n20 F10) — a relative path (an edit tool rarely reports an absolute one) resolves against the chat's
    /// folder first, so it opens exactly where the edit landed.
    func activityCellOpenFile(path: String) {
        let folder = (session as? ChatSessionMoreActions)?.workingDirectory
        guard let url = FileLinks.url(ChangedFiles.resolve(path, in: folder)) else { return }
        _ = openFileLink(url)
    }

    /// [transcript] "Review", or a file row's held "Review in Changes": the chat's Changes page. `path` is the edit
    /// tool's own (its folder may differ from the Changes list's repo-relative one — `ChangedFiles.match` allows for
    /// that), so it is passed through unresolved.
    func activityCellReviewChanges(highlighting path: String?) {
        menus?.presentChanges(highlighting: path)
    }

    /// [tasks] "Added to Tasks": the Tasks page, and that task's sheet when a row was tapped.
    func activityCellOpenTask(id: String?) {
        TasksHub.open(taskID: id)
    }

    /// [tasks] "Ask Hermes to Help": this chat's bot is asked to take its part (the task's title and id in the message,
    /// "Help me with “…”" in your bubble).
    func activityCellAskHelp(taskId: String, title: String) {
        AppLog.note("tasks", "chat card asked for help with a task")
        sendFromCard(TodoWords.helpMessage(title: title, id: taskId), display: "Help me with “\(title)”")
    }

    /// [tasks] Its Undo: `DELETE /tasks/{id}` on this chat's gateway.
    func activityCellUndoTasks(ids: [String], done: @escaping (Bool) -> Void) {
        let client = (session as? LiveChatSession)?.client
        Task {
            let ok = await TasksHub.undo(ids, client: client)
            AppLog.note("tasks", "chat undo \(ids.count) → \(ok ? "ok" : "failed")")
            done(ok)
        }
    }

    /// [task-lists] A tap on a bot's offer: `POST /tasks/offers/{id}` on this chat's gateway.
    func activityCellAnswerOffer(id: String, action: TodoOfferAction, list: Bool, done: @escaping (Bool) -> Void) {
        let client = (session as? LiveChatSession)?.client
        Task {
            let ok = await TasksHub.answerOffer(id, action, list: list, client: client)
            AppLog.note("tasks", "chat offer \(action.rawValue) → \(ok ? "ok" : "failed")")
            done(ok)
        }
    }

    /// [goals step 3] A tap on a goal's card: `POST /tasks/offers/{id}` with `plan` / `in_goal`.
    func activityCellAnswerGoalOffer(id: String, action: TodoOfferAction, plan: Bool, inGoal: Bool, done: @escaping (Bool) -> Void) {
        let client = (session as? LiveChatSession)?.client
        Task {
            let ok = await TasksHub.answerOffer(id, action, list: true, plan: plan, inGoal: inGoal, client: client)
            AppLog.note("goals", "chat goal card \(action.rawValue) → \(ok ? "ok" : "failed")")
            done(ok)
        }
    }

    /// [chat-mark-done] Mark Done, Keep Open or Undo on a bot's offer to close a task: the Tasks store's own calls, as on
    /// the task's page. A refused save leaves the card as it was and says why under the bar.
    func activityCellCloseTask(id: String, action: TodoCloseCards.Action, done: @escaping (Bool) -> Void) {
        let client = (session as? LiveChatSession)?.client
        Task {
            let (ok, reason) = await TasksHub.closeTask(id, action, client: client)
            AppLog.note("tasks", "chat close card \(action.rawValue) → \(ok ? "ok" : "failed")")
            if !ok, let reason {
                showNotice(reason, duration: 3, spinner: false)
                HQAnnounce.say(reason)
            }
            done(ok)
        }
    }

    /// [goals step 3] Change It: in the goal's own chat the cursor goes to this composer; elsewhere the goal's chat opens.
    func activityCellChangeGoalOffer(goal: String?) {
        guard let goal, goalChatID != goal, TasksHub.openGoal(goal, chat: true) else { focusComposer(); return }
    }

    /// [goals step 3] "2 more ›": every milestone and task on the card, in a sheet.
    func activityCellShowGoalOffer(id: String) {
        guard let offer = TodoOfferStates.live(id).offer else { return }
        let bots = MorePages.context?.bots ?? []
        let sheet = GoalOfferAllSheet.make(offer, goal: TodoOfferStates.goal(offer.goal)) { PagesNames.botName($0 ?? "default", bots: bots) }
        present(sheet, animated: true)
    }
}

/// The reply menu's Show / Hide Steps for the menus stream (`1x-menus.md` §9): nil when the reply has none.
enum StepsMenu {
    static func item(forMessage messageId: String, in chat: ChatViewController) -> UIAction? {
        chat.activity.stepsMenuItem(forMessage: messageId)
    }
}

/// A cell's long-press menu takes extra items from the screen (Show / Hide Steps until the menus stream lands).
@MainActor protocol ChatCellMenuExtending: AnyObject {
    func chatCellMenuItems(rowId: String) -> [UIMenuElement]
}
