import RavineAppCore
import RavineClient
import SwiftUI

/// The sleek machined `e3` dialog that sets up a computer: its name, its starting network mode
/// and, when one is chosen, a file or folder of the Mac copied in once it runs.
///
/// Nothing is shown before the engine has it (`app-shows-only-real-states`): the dialog waits
/// while setup is under way, and with a copy-in through the start and the copy that follow it.
/// Once done, it closes and opens the new computer, whose screen shows the copy's result.
///
/// When recipes are registered, the computer starts blank or from one of them
/// (`made-from-a-recipe`). A recipe picked shows what it adds, the hosts it allows and the secrets
/// it needs before anything is made (`recipe-names-its-needs`), and the computer is then made by
/// the `ravine` command of the app (`RecipeSetupRun`), which checks the recipe first.
struct NewComputerPanel: View {
    /// The store of the host the window shows.
    let shownStore: RavineStore
    /// Every host, when remote hosts are registered: the computer is set up on the one picked.
    let fleet: FleetStore?
    let onClose: @MainActor () -> Void

    init(store: RavineStore, fleet: FleetStore? = nil, onClose: @escaping @MainActor () -> Void) {
        shownStore = store
        self.fleet = fleet
        self.onClose = onClose
        _pickedHost = State(initialValue: fleet?.selectedHost ?? .local)
    }

    /// The host the computer is set up on.
    @State private var pickedHost: HostID

    /// The host picked, or the one the window shows once that one is taken off the list: the
    /// dialog names the server it sets up on, never another.
    static func shownHost(picked: HostID, in fleet: FleetStore?) -> HostID {
        guard let fleet else { return picked }
        return fleet.store(for: picked) != nil ? picked : fleet.selectedHost
    }

    /// Whether a file or folder of this Mac can be copied in on `host`: the engine reads the path on
    /// its own disk, so a server would copy what it has there, or nothing.
    static func takesCopyIn(on host: HostID) -> Bool { !host.isRemote }

    private var host: HostID { Self.shownHost(picked: pickedHost, in: fleet) }

    /// The store of `host`: the setup is sent to its engine, and its state is shown.
    private var store: RavineStore {
        fleet?.store(for: host) ?? shownStore
    }

    private var hostChoices: [HostID] { fleet?.newComputerHosts ?? [] }

    /// Whether every name of `hosts` can be read in a row of equal parts: with more, or longer ones,
    /// several are cut to the same few letters, and the computer goes to the one picked.
    static func fitsSegments(_ hosts: [HostID]) -> Bool {
        hosts.count <= 3 && hosts.allSatisfy { $0.displayName.count <= 14 }
    }

    @State private var name = ""
    @State private var choice = NetworkMode.limited
    @State private var mine: Submission?
    @State private var asked: (name: String, history: String?)?
    @State private var copyIn = ImportChoice()
    /// The computer a setup with a copy-in made, while its start and its copy run.
    @State private var chainComputer: UInt64?
    /// The recipes registered on this Mac, read when the dialog opens.
    @State private var recipes: [RecipeEntry] = []
    /// Those an earlier Ravine registered, shown and not offered.
    @State private var olderRecipes: [String] = []
    /// What the computer starts from: nil is read as blank.
    @State private var source: ComputerSource? = .blank
    @State private var recipeRun = RecipeSetupRun()
    @FocusState private var nameFocused: Bool

    @Environment(\.palette) private var palette
    @Environment(\.recipeService) private var recipeService

    private static let width: CGFloat = 400

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sendingOwn: Bool {
        store.sent(mine)?.isBusy == true
    }

    private var busy: Bool {
        sendingOwn || chainComputer != nil || store.actions[.newComputer(name: trimmedName)] != nil || recipeBusy
    }

    /// Whether the name and the mode are taken: from the setup this dialog sent until it closes. A name
    /// that another setup uses is not this one's, and stays editable.
    static func isTaken(sending: Bool, copyingIn: Bool, fromRecipe: Bool) -> Bool { sending || copyingIn || fromRecipe }

    private var isTaken: Bool {
        Self.isTaken(sending: sendingOwn, copyingIn: chainComputer != nil, fromRecipe: recipeBusy)
    }

    /// The recipe picked, among those registered.
    private var pickedRecipe: RecipeEntry? {
        guard let name = source?.recipeName else { return nil }
        return recipes.first { $0.name == name }
    }

    /// The computer a recipe run made, once the host's state shows it.
    private var recipeMade: UInt64? {
        guard case .made(let name) = recipeRun.phase else { return nil }
        return store.projection?.computers.first { $0.name == name }?.id
    }

    /// A recipe run under way, or done with its computer not shown by the host yet.
    private var recipeBusy: Bool {
        if recipeRun.isRunning { return true }
        if case .made = recipeRun.phase { return recipeMade == nil }
        return false
    }

    private var sourceItems: [MachinedMenuPicker<ComputerSource>.Item] {
        [.init(value: .blank, title: ComputerSource.blankTitle)]
            + recipes.map { .init(value: .recipe($0.name), title: $0.name, detail: $0.system) }
            + olderRecipes.map {
                .init(value: .recipe($0), title: $0, detail: "from an earlier Ravine", isEnabled: false)
            }
    }

    /// Where the setup's copy-in is, once the setup made its computer.
    private var chainPhase: CopyInPhase? {
        chainComputer.map { CopyInPhase.of(computer: $0, in: store.projection, imports: store.importsByComputer) }
    }

    /// Why the copy-in cannot be sent as chosen: its item's name is no destination the engine
    /// takes.
    private var copyInProblem: String? {
        copyIn.destProblem.map(ImportWording.destProblem)
    }

    private var activeBaseImageStatus: BaseImageStatus? {
        guard busy, let status = store.baseImageStatus, status.isActive else { return nil }
        return status
    }

    var body: some View {
        FloatingPanelLayer(
            width: Self.width, onDismiss: close, accessibilityIdentifier: RavineAccessibilityID.panelNewComputer,
            accessibilityTitle: "New computer", topInset: 64, dimBackdrop: false
        ) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(
                    title: "New computer", closeAccessibilityIdentifier: RavineAccessibilityID.panelNewComputerClose,
                    onClose: close)
                Hairline()
                // A recipe may allow 64 hosts: the form scrolls, and why a set-up failed and Set up stay in
                // view under it.
                PanelForm { form } said: { said } footer: { footer }
            }
            .background(palette.e3)
            .onKeyPress(.escape) {
                escape()
                return .handled
            }
        }
        .onExitCommand { escape() }
        .onAppear {
            nameFocused = true
            recipeRun.isShown = true
            // Read before the first frame, so the choice is there when the dialog is.
            let catalog = recipeService.catalog()
            recipes = catalog.recipes
            olderRecipes = catalog.earlierRavine
            AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: true)
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            nameFocused = true
        }
        .onDisappear {
            mine = nil
            // It goes on, kept by the fleet, which says how it failed from here on.
            recipeRun.isShown = false
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: false)
        }
        .onChange(of: store.sent(mine)?.isDone == true) { _, done in
            if done { openMade() }
        }
        .onChange(of: chainPhase) { _, phase in
            if phase?.isOver == true { openChainComputer() }
        }
        .onChange(of: chainComputer.map { store.projection?.computer($0) == nil } ?? false) { _, gone in
            // Dropped before its copy ended: nothing is left to open.
            if gone { close() }
        }
        .onChange(of: recipeMade) { _, made in
            guard let made else { return }
            close()
            openOnPickedHost(made)
        }
        .onChange(of: name) { formChanged() }
        .onChange(of: choice) { formChanged() }
        .onChange(of: copyIn) { formChanged() }
        .onChange(of: host) {
            if !Self.takesCopyIn(on: host) { copyIn = ImportChoice() }
            formChanged()
        }
        .onChange(of: source) {
            // A computer made from a recipe takes no copy-in: one chosen before is let go.
            if pickedRecipe != nil { copyIn = ImportChoice() }
            formChanged()
        }
    }

    /// What an earlier try said is about the form as it was.
    private func formChanged() {
        if !sendingOwn { mine = nil }
        recipeRun.reset()
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            if hostChoices.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader("Server")
                    Group {
                        if Self.fitsSegments(hostChoices) {
                            SegmentedGhostControl(options: hostChoices, active: host, title: \.displayName) { pickedHost = $0 }
                        } else {
                            MachinedMenuPicker(
                                selection: Binding(get: { host }, set: { if let picked = $0 { pickedHost = picked } }),
                                items: hostChoices.map { .init(value: $0, title: $0.displayName) },
                                accessibilityTitle: "Server")
                        }
                    }
                    .disabled(busy)
                    .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerHostPicker)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Name")
                RavineTextField(
                    placeholder: "name",
                    text: $name,
                    monospaced: true,
                    externalFocus: $nameFocused,
                    accessibilityLabel: "Name",
                    accessibilityIdentifier: RavineAccessibilityID.panelNewComputerNameField,
                    onSubmit: create
                )
                .disabled(isTaken)
            }
            if !recipes.isEmpty || !olderRecipes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader("Starts from")
                    MachinedMenuPicker(
                        selection: $source, items: sourceItems, placeholder: ComputerSource.blankTitle,
                        accessibilityTitle: "Starts from"
                    )
                    .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerSource)
                    if let recipe = pickedRecipe {
                        RecipeSummaryList(rows: recipe.summary)
                    }
                    if !olderRecipes.isEmpty {
                        Text(verbatim: UserText.recipesOfEarlierRavine(olderRecipes))
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(busy)
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Network")
                SegmentedGhostControl(options: [.closed, .limited, .open], active: choice, title: \.title) { choice = $0 }
                    .disabled(isTaken)
                HStack(spacing: 6) {
                    Image(systemName: choice.symbol)
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(choice.summary)
                        .font(.ravine(.small))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.ink2)
            }
            if pickedRecipe == nil {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(DesignCopy.Imports.copyIn)
                    if Self.takesCopyIn(on: host) {
                        ImportSourceRow(choice: $copyIn, ids: .newComputer)
                    } else {
                        Text(DesignCopy.Imports.onServer)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if copyIn.source != nil {
                        ImportOptionSwitches(choice: $copyIn, ids: .newComputer)
                    }
                    if let copyInProblem {
                        Text(copyInProblem)
                            .font(.ravine(.small))
                            .foregroundStyle(palette.carmine)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(busy)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerCopyIn)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// How the set-up goes, why the last try was not done, or that nothing can be sent now.
    @ViewBuilder private var said: some View {
        if let status = activeBaseImageStatus {
            baseImageProgressCard(status)
        } else if recipeBusy {
            Text(RecipeSetupRun.progressText)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
        } else if case .failed(let text) = recipeRun.phase {
            Text(verbatim: text)
                .font(.ravine(.small))
                .foregroundStyle(palette.carmine)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerRecipeFailure)
        } else if let text = store.sent(mine)?.text {
            Text(text)
                .font(.ravine(.small))
                .foregroundStyle(store.sent(mine)?.isBusy == true ? palette.ink2 : palette.carmine)
                .fixedSize(horizontal: false, vertical: true)
        } else if !store.connectionState.isLive && !busy {
            Text(store.connectionState.userMessage)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func baseImageProgressCard(_ status: BaseImageStatus) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                BusySpinner(size: 11, color: palette.clay)
                Text(status.phaseTitle)
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: status.detailText)
                    .font(.ravineMono(.caption))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            BaseImageProgressBar(fraction: status.fraction)
            Text(status.captionText)
                .font(.ravine(.caption))
                .foregroundStyle(palette.ink3)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.e2, in: RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                .strokeBorder(palette.line, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerProgress)
        .accessibilityLabel(status.phaseTitle)
        .accessibilityValue(status.detailText)
    }

    private var footer: some View {
        let buttonBusy = busy && activeBaseImageStatus == nil
        return HStack(spacing: 8) {
            if let phase = chainPhase, let text = phase.progressText {
                HStack(spacing: 6) {
                    BusySpinner(size: 11, color: palette.ink2)
                    Text(text)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                    Text(verbatim: "\(phase.step)/\(CopyInPhase.steps)")
                        .font(.ravineMono(.caption))
                        .foregroundStyle(palette.ink3)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerCopyInProgress)
            } else if busy, store.sent(mine)?.text == nil, activeBaseImageStatus == nil {
                HStack(spacing: 6) {
                    BusySpinner(size: 11, color: palette.ink2)
                    Text(UserAction.Kind.setUpComputer.progressText)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            ActionButton(title: "Cancel") { close() }
                .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerCancel)
            ActionButton(title: "Set up", role: .primary, isBusy: buttonBusy) { create() }
                .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerCreate)
                .disabled(!buttonBusy && (busy || trimmedName.isEmpty || !store.connectionState.isLive || copyInProblem != nil))
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    private func escape() {
        AppKitTracerBridge.shared.noteEscape("panel.escape.newComputer", fields: ["step": "close"])
        close()
    }

    private func close() {
        mine = nil
        asked = nil
        chainComputer = nil
        onClose()
    }

    private func create() {
        let name = trimmedName
        guard !busy, !name.isEmpty, copyInProblem == nil else { return }
        let history = store.projection?.history
        asked = (name, history)
        if let recipe = pickedRecipe {
            mine = nil
            if let fleet {
                fleet.makeFromRecipe(
                    recipeRun, computer: name, mode: choice, recipe: recipe.name, host: host, service: recipeService)
            } else {
                recipeRun.start(computer: name, mode: choice, recipe: recipe.name, host: host, service: recipeService)
            }
            return
        }
        if copyIn.source != nil {
            guard Self.takesCopyIn(on: host), let spec = copyIn.spec else { return }
            mine.record(store.submit(.setUpComputerWithCopyIn(name: name, networkMode: choice, copyIn: spec), history: history))
        } else {
            mine.record(store.submit(.setUpComputer(name: name, networkMode: choice), history: history))
        }
    }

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

    private func openMade() {
        guard case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
              case .done(let accepted) = ended.end
        else { return }
        let made = asked.flatMap { Self.computerToOpen(after: accepted, name: $0.name, askedIn: $0.history, store: store) }
        // A copy-in goes on after the setup: the panel stays through the start and the copy.
        if copyIn.source != nil, let made {
            chainComputer = made
            if CopyInPhase.of(computer: made, in: store.projection, imports: store.importsByComputer).isOver {
                openChainComputer()
            }
            return
        }
        close()
        if let made { openOnPickedHost(made) }
    }

    /// Shows the computer made, on the host it was set up on.
    private func openOnPickedHost(_ computer: UInt64) {
        if let fleet {
            fleet.open(FleetComputerRef(host: host, computer: computer))
        } else {
            store.openComputer(computer)
        }
    }

    /// The copy-in ended, placed or not: the computer opens, and its screen shows the result.
    private func openChainComputer() {
        guard let made = chainComputer else { return }
        close()
        if store.projection?.computer(made) != nil { openOnPickedHost(made) }
    }
}

/// What the recipe picked adds and needs, all of it, before anything is made from it.
struct RecipeSummaryList: View {
    let rows: [RecipeSummaryRow]

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.title)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .frame(width: 104, alignment: .leading)
                    Text(verbatim: row.text)
                        .font(.ravineMono(.caption))
                        .foregroundStyle(row.values.isEmpty ? palette.ink3 : palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.e2, in: RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                .strokeBorder(palette.line, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.panelNewComputerRecipeSummary)
    }
}

/// Thin 4pt machined progress bar (`e4` track, `clay` fill) used during one-time base Linux image
/// acquisition. Shows a determinate bar when `fraction` is known, and a smooth glide (or static
/// centered bar under Reduce Motion) while offline Linux prep runs.
private struct BaseImageProgressBar: View {
    let fraction: Double?

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var gliding = false

    var body: some View {
        GeometryReader { geo in
            let width = max(0, geo.size.width)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(palette.e4)
                if let fraction {
                    let clamped = min(1, max(0, fraction))
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(palette.clay)
                        .frame(width: clamped > 0 ? max(4, width * clamped) : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: clamped)
                } else {
                    let barWidth = max(24, width * 0.32)
                    let travel = max(0, width - barWidth)
                    let offsetX: CGFloat = reduceMotion ? travel * 0.5 : (gliding ? travel : 0)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(palette.clay.opacity(0.85))
                        .frame(width: barWidth)
                        .offset(x: offsetX)
                        .animation(
                            (!reduceMotion && gliding) ? .easeInOut(duration: 1.1).repeatForever(autoreverses: true) : nil,
                            value: gliding
                        )
                        .onAppear { gliding = !reduceMotion }
                        .onDisappear { gliding = false }
                        .onChange(of: reduceMotion) { _, reduce in gliding = !reduce }
                }
            }
        }
        .frame(height: 4)
        .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Where the dialog finds the registered recipes and the command that makes a computer from
/// one: the app's own, unless a test or a preview gives another.
private struct RecipeServiceKey: EnvironmentKey {
    static let defaultValue: RecipeService = .bundled()
}

extension EnvironmentValues {
    var recipeService: RecipeService {
        get { self[RecipeServiceKey.self] }
        set { self[RecipeServiceKey.self] = newValue }
    }
}
