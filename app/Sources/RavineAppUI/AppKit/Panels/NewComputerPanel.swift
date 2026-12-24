import AppKit
import Observation
import RavineAppCore
import RavineClient

/// The dialog that sets up a computer: its server once a remote one is added, its name, what it starts
/// from (blank, or a registered recipe, shown with all it adds and needs before anything is made), its
/// starting network mode and, on this Mac, a file or folder copied in once it runs.
///
/// Nothing is shown before the engine has it: the dialog waits while the set-up is under way, and with a
/// copy-in through the start and the copy that follow it. Once done, it closes and opens the computer.
final class NewComputerPanel: PanelPane {
    private typealias ID = RavineAccessibilityID
    static let width: CGFloat = 400

    /// How the window shows it.
    static func panel(_ model: ShellModel, recipes: RecipeService = .bundled()) -> OverlayPanel {
        let view = NewComputerPanel(model, recipes: recipes)
        return OverlayPanel(view: view, focus: view.name.input, title: "New computer", id: ID.panelNewComputer, width: width, dims: false)
    }

    /// What the person chose and what the dialog sent.
    @MainActor @Observable final class Draft {
        var host: HostID
        var name = ""
        var mode = NetworkMode.limited
        var source = ComputerSource.blank
        var mine: Submission?
        /// What was sent last, where and in which history: what comes of it is looked for there alone.
        var asked: Asked?
        /// The computer a set-up with a copy-in made, while its start and its copy run.
        var chain: UInt64?

        init(host: HostID) { self.host = host }

        struct Asked { let host: HostID, name: String, history: String? }
    }

    let draft: Draft
    let name = OpticalField("name", id: ID.panelNewComputerNameField, label: "Name", face: .mono)
    let hosts = OpticalPicker("", label: "Server", id: ID.panelNewComputerHostPicker)
    let source = OpticalPicker(ComputerSource.blankTitle, label: "Starts from", id: ID.panelNewComputerSource)
    let network = OpticalSegments<NetworkMode>([.closed, .limited, .open], active: .limited, label: "Network", title: \.title)
    let copyIn = ImportSourceForm(ids: .newComputer)
    let cancel = OpticalButton("Cancel", id: ID.panelNewComputerCancel)
    let create = OpticalButton("Set up", style: .primary, id: ID.panelNewComputerCreate)
    let run = RecipeSetupRun()

    private let header = PanelHead("New computer", closeID: ID.panelNewComputerClose)
    private let form = Stack.column(spacing: 6), said = Stack.column(spacing: 6), saidBox = Pane(), footer = PanelFoot()
    private let card = BaseImageCard()
    private let service: RecipeService
    /// The recipes registered on this Mac, and those an earlier Ravine registered: shown, not offered.
    private let recipes: [RecipeEntry], older: [String]

    /// `catalog` is what `service` finds registered, unless another is given.
    init(_ model: ShellModel, recipes service: RecipeService = .bundled(), catalog: RecipeCatalog? = nil) {
        draft = Draft(host: model.fleet.selectedHost)
        self.service = service
        // Read before the first frame, so the choice is there when the dialog is.
        let catalog = catalog ?? service.catalog()
        recipes = catalog.recipes
        older = catalog.earlierRavine
        super.init(model)
        let formBox = Pane()
        formBox.pin(form, x: 14, y: 14)
        saidBox.pin(said, x: 14, y: 8)
        pin(Stack.column([header, OpticalDivider(), OpticalScroll(formBox), saidBox, footer], spacing: 0))
        copyIn.setGroup(ID.panelNewComputerCopyIn)

        header.close.onPress = { [weak self] in self?.close() }
        cancel.onPress = { [weak self] in self?.close() }
        name.onChange = { [weak self] in
            self?.draft.name = $0
            self?.formChanged()
        }
        network.onSelect = { [weak self] in
            self?.draft.mode = $0
            self?.formChanged()
        }
        copyIn.onChange = { [weak self] _ in
            self?.formChanged()
            self?.needsUpdateConstraints = true
        }
        // The form is there before the dialog shows: its name takes the keyboard as it opens.
        update()
    }

    /// What an earlier try said was about the form as it was.
    private func formChanged() {
        if !sendingOwn { draft.mine = nil }
        run.reset()
    }

    private func start(from source: ComputerSource) {
        // A computer made from a recipe takes no copy-in: one chosen before is let go.
        if source.recipeName != nil { copyIn.choice = ImportChoice() }
        draft.source = source
        formChanged()
    }

    // MARK: What the form says

    /// The server picked, or the one the window shows once that one is taken off the list.
    var host: HostID { NewComputerPanel.shownHost(picked: draft.host, in: model.fleet) }
    /// The store of `host`: the set-up is sent to its engine, and its state is shown.
    var store: RavineStore { model.fleet.store(for: host) ?? model.store }
    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var sendingOwn: Bool { store.sent(draft.mine)?.isBusy == true }
    private var pickedRecipe: RecipeEntry? { draft.source.recipeName.flatMap { name in recipes.first { $0.name == name } } }
    private var copyInProblem: String? { copyIn.choice.destProblem.map(ImportWording.destProblem) }

    /// What was sent, while the server and the history it was sent to are those shown: in another the same
    /// numbers and names are of other computers.
    private var asked: Draft.Asked? {
        draft.asked.flatMap { $0.host == host && store.projection?.history == $0.history ? $0 : nil }
    }

    /// The computer a recipe run made, once the server's state shows it.
    private var recipeMade: UInt64? {
        guard asked != nil, case .made(let name) = run.phase else { return nil }
        return store.projection?.computers.first { $0.name == name }?.id
    }

    /// A recipe run under way, or done with its computer not shown by the server yet.
    private var recipeBusy: Bool {
        if case .made = run.phase { return asked != nil && recipeMade == nil }
        return run.isRunning
    }

    var isBusy: Bool { sendingOwn || draft.chain != nil || store.actions[.newComputer(name: trimmedName)] != nil || recipeBusy }
    private var isTaken: Bool { NewComputerPanel.isTaken(sending: sendingOwn, copyingIn: draft.chain != nil, fromRecipe: recipeBusy) }

    /// Where the set-up's copy-in is, once the set-up made its computer.
    private var chainPhase: CopyInPhase? {
        asked == nil ? nil : draft.chain.map { CopyInPhase.of(computer: $0, in: store.projection, imports: store.importsByComputer) }
    }

    /// The one-time set-up of the base Linux image, while this dialog waits on it.
    private var baseImage: BaseImageStatus? {
        guard isBusy, let status = store.baseImageStatus, status.isActive else { return nil }
        return status
    }

    override func update() {
        let store = store, host = host, busy = isBusy, taken = isTaken, recipe = pickedRecipe, sent = store.sent(draft.mine)
        let choices = model.fleet.newComputerHosts, base = baseImage, live = store.connectionState.isLive
        // The set-up is sent to the server and in the history the form was written for.
        let history = store.projection?.history

        var blocks: [PanelBlock] = []
        func section(_ title: String) { blocks.append(.section(title, isFirst: blocks.isEmpty)) }
        if choices.count > 1 {
            section("Server")
            hosts.show(choices.map { choice in
                .init(id: choice.displayName, title: choice.displayName, isChecked: choice == host) { [draft] in draft.host = choice }
            })
            hosts.isEnabled = !busy
            blocks.append(.kept("hosts", hosts))
        }
        section("Name")
        name.isEnabled = !taken
        blocks.append(.kept("name", name))
        if !recipes.isEmpty || !older.isEmpty {
            section("Starts from")
            func item(_ id: String, _ title: String, _ from: ComputerSource, detail: String? = nil, isEnabled: Bool = true) -> MenuSurface.Item {
                .init(id: id, title: title, detail: detail, isChecked: draft.source == from, isEnabled: isEnabled) { [weak self] in
                    self?.start(from: from)
                }
            }
            source.show([item("source.blank", ComputerSource.blankTitle, .blank)]
                + recipes.map { item("source.\($0.name)", $0.name, .recipe($0.name), detail: $0.system) }
                + older.map { item("older.\($0)", $0, .recipe($0), detail: "from an earlier Ravine", isEnabled: false) })
            source.isEnabled = !busy
            blocks.append(.kept("source", source))
            if let recipe { blocks.append(Self.summary(recipe)) }
            if !older.isEmpty { blocks.append(.text(UserText.recipesOfEarlierRavine(older), .ink3)) }
        }
        section("Network")
        network.active = draft.mode
        network.isEnabled = !taken
        blocks.append(.kept("network", network))
        blocks.append(PanelBlock("mode.\(draft.mode.rawValue)") { [mode = draft.mode] in
            Stack.row([Glyph(mode.symbol, size: 10), OpticalLabel(mode.summary, .ink2, size: Plex.Size.small)], spacing: 6)
        })
        if recipe == nil {
            section(DesignCopy.Imports.copyIn)
            copyIn.isEnabled = !busy
            // The engine reads the path on its own disk: a server would copy what it has there, or nothing.
            blocks.append(NewComputerPanel.takesCopyIn(on: host) ? .kept("copyIn", copyIn) : .text(DesignCopy.Imports.onServer, .ink3))
            if let copyInProblem { blocks.append(.text(copyInProblem, .carmine)) }
        }
        form.show(blocks)

        // How the set-up goes, why the last try was not done, or that nothing can be sent now.
        var says: [PanelBlock] = []
        if let base {
            card.show(base)
            says = [.kept("progress", card)]
        } else if recipeBusy {
            says = [.text(RecipeSetupRun.progressText)]
        } else if case .failed(let text) = run.phase {
            says = [PanelBlock("failed.\(text)") {
                let label = OpticalLabel(text, .carmine, size: Plex.Size.small, lines: 8)
                label.isSelectable = true
                label.setAccessibilityIdentifier(ID.panelNewComputerRecipeFailure)
                return label
            }]
        } else if let text = sent?.text {
            says = [.text(text, sent?.isBusy == true ? .ink2 : .carmine)]
        } else if !live, !busy {
            says = [.text(store.connectionState.userMessage)]
        }
        said.show(says)
        saidBox.setShown(!says.isEmpty)

        var foot: [PanelBlock] = []
        if let phase = chainPhase, let text = phase.progressText {
            foot.append(PanelBlock("chain.\(phase.step)") {
                let step = OpticalLabel("\(phase.step)/\(CopyInPhase.steps)", .ink3, face: .mono, size: Plex.Size.caption)
                let row = Stack.row([Spinner(size: 11), OpticalLabel(text, .ink2, size: Plex.Size.small), step], spacing: 6)
                row.setAccessibilityIdentifier(ID.panelNewComputerCopyInProgress)
                return row
            })
        } else if busy, sent?.text == nil, base == nil {
            foot.append(.busy(UserAction.Kind.setUpComputer.progressText))
        }
        footer.row.show(foot + [.gap, .kept("cancel", cancel), .kept("create", create)])
        create.isBusy = busy && base == nil
        create.isEnabled = create.isBusy || !(busy || trimmedName.isEmpty || !live || copyInProblem != nil)
        create.onPress = { [weak self] in self?.send(to: host, history: history) }
        name.onSubmit = create.onPress
    }

    /// What the recipe picked adds and needs, all of it, before anything is made from it.
    private static func summary(_ recipe: RecipeEntry) -> PanelBlock {
        PanelBlock("recipe.\(recipe.name).\(recipe.summary.map(\.text).joined(separator: "|"))") {
            let rows = recipe.summary.map { row -> NSView in
                let key = OpticalLabel(row.title, .ink3, size: Plex.Size.small)
                key.fix(width: 104)
                let value = OpticalLabel(row.text, row.values.isEmpty ? .ink3 : .ink, face: .mono, size: Plex.Size.caption, lines: 0).spreading()
                let line = Stack.filled([key, value], spacing: 8)
                line.alignment = .firstBaseline
                return line
            }
            let box = Pane(Stack.column(rows, spacing: 5), on: .edged(.e2, .line), x: 10, y: 10)
            box.setGroup(ID.panelNewComputerRecipeSummary)
            return box
        }
    }

    // MARK: What it does

    override func mounted(_ isMounted: Bool) {
        // A run goes on once the dialog is gone, kept by the fleet, which says how it failed from then on.
        run.isShown = isMounted
        if !isMounted { draft.mine = nil }
    }

    override func follow() -> [Task<Void, Never>] {
        [
            followValue { [weak self] in self.map { $0.store.sent($0.draft.mine)?.isDone == true } ?? false } _: { [weak self] _, done in
                if done { self?.openMade() }
            },
            followValue { [weak self] in self?.chainPhase } _: { [weak self] _, phase in
                if phase?.isOver == true { self?.openChainComputer() }
            },
            // Dropped before its copy ended: nothing is left to open.
            followValue { [weak self] in self.flatMap { panel in panel.draft.chain.map { panel.store.projection?.computer($0) == nil } } ?? false } _: {
                [weak self] _, gone in if gone { self?.close() }
            },
            followValue { [weak self] in self?.recipeMade } _: { [weak self] _, made in
                guard let self, let made else { return }
                let host = self.host
                self.close()
                self.model.fleet.open(FleetComputerRef(host: host, computer: made))
            },
            followValue { [weak self] in self?.host } _: { [weak self] before, host in
                guard let self, before != nil, let host else { return }
                // What was sent to the other server goes on there: the dialog waits on nothing here.
                (self.draft.chain, self.draft.asked, self.draft.mine) = (nil, nil, nil)
                if !NewComputerPanel.takesCopyIn(on: host) { self.copyIn.choice = ImportChoice() }
                self.formChanged()
            },
        ]
    }

    private func close() {
        draft.mine = nil
        draft.asked = nil
        draft.chain = nil
        model.shell.close(.newComputer)
    }

    private func send(to pinned: HostID, history: String?) {
        let name = trimmedName, store = store
        guard host == pinned, !isBusy, !name.isEmpty, copyInProblem == nil else { return }
        draft.asked = Draft.Asked(host: pinned, name: name, history: history)
        if let recipe = pickedRecipe {
            draft.mine = nil
            model.fleet.makeFromRecipe(run, computer: name, mode: draft.mode, recipe: recipe.name, host: host, service: service)
        } else if copyIn.choice.source != nil {
            guard NewComputerPanel.takesCopyIn(on: host), let spec = copyIn.choice.spec else { return }
            draft.mine.record(store.submit(.setUpComputerWithCopyIn(name: name, networkMode: draft.mode, copyIn: spec), history: history))
        } else {
            draft.mine.record(store.submit(.setUpComputer(name: name, networkMode: draft.mode), history: history))
        }
    }

    /// The set-up is done. With a copy-in, the dialog stays through the start and the copy.
    private func openMade() {
        let store = store, host = host
        guard let asked, case .started(let id)? = draft.mine, case .ended(let ended)? = store.actions[id], case .done(let accepted) = ended.end
        else { return }
        let made = NewComputerPanel.computerToOpen(after: accepted, name: asked.name, askedIn: asked.history, store: store)
        if copyIn.choice.source != nil, let made {
            draft.chain = made
            if CopyInPhase.of(computer: made, in: store.projection, imports: store.importsByComputer).isOver { openChainComputer() }
            return
        }
        close()
        if let made { model.fleet.open(FleetComputerRef(host: host, computer: made)) }
    }

    /// The copy-in ended, placed or not: the computer opens, and its screen shows the result.
    private func openChainComputer() {
        guard asked != nil, let made = draft.chain else { return }
        let store = store, host = host
        close()
        if store.projection?.computer(made) != nil { model.fleet.open(FleetComputerRef(host: host, computer: made)) }
    }
}

/// The one-time set-up of the base Linux image, while a set-up waits on it: its step, how far it is,
/// and what it is for.
final class BaseImageCard: Pane {
    private let title = OpticalLabel(size: Plex.Size.small, weight: .medium)
    private let detail = OpticalLabel("", .ink2, face: .mono, size: Plex.Size.caption)
    private let caption = OpticalLabel("", .ink3, size: Plex.Size.caption, lines: 2)
    private let bar = ProgressBar()

    init() {
        super.init()
        pin(PlateView(.edged(.e2, .line)))
        pin(Stack.column([Stack.bar([Spinner(size: 11, .clay), title], [detail], spacing: 7), bar, caption], spacing: 7), x: 10, y: 10)
        setGroup(RavineAccessibilityID.panelNewComputerProgress)
    }

    func show(_ status: BaseImageStatus) {
        title.text = status.phaseTitle
        detail.text = status.detailText
        caption.text = status.captionText
        bar.fraction = status.fraction
        setAccessibilityLabel(status.phaseTitle)
        setAccessibilityValue(status.detailText)
    }
}

// MARK: - What it sets up

extension NewComputerPanel {
    /// The host picked, or the one the window shows once that one is taken off the list: the
    /// dialog names the server it sets up on, never another.
    static func shownHost(picked: HostID, in fleet: FleetStore?) -> HostID {
        guard let fleet else { return picked }
        return fleet.store(for: picked) != nil ? picked : fleet.selectedHost
    }

    /// Whether a file or folder of this Mac can be copied in on `host`: the engine reads the path on
    /// its own disk, so a server would copy what it has there, or nothing.
    static func takesCopyIn(on host: HostID) -> Bool { !host.isRemote }

    /// Whether the name and the mode are taken: from the setup this dialog sent until it closes. A name
    /// that another setup uses is not this one's, and stays editable.
    static func isTaken(sending: Bool, copyingIn: Bool, fromRecipe: Bool) -> Bool { sending || copyingIn || fromRecipe }

    /// The computer to open once the setup named `name`, asked in `history`, is done: the one
    /// the engine said it made, or, when its answer named none, the one of that name. None in
    /// another history, where the same number names another computer.
    static func computerToOpen(
        after accepted: RavineAcceptedResult, name: String, askedIn history: String?, store: RavineStore
    ) -> UInt64? {
        guard let p = store.projection, p.history == history else { return nil }
        if let made = accepted.computer { return p.computer(made) != nil ? made : nil }
        return p.computers.first { $0.name == name }?.id
    }
}
