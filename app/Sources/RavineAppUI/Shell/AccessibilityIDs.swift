import SwiftUI

/// The accessibility identifiers of the shell's controls, in one place. Tools that drive the app
/// and tests find a control by its identifier, which stays the same whatever the control shows
/// or wherever it is. VoiceOver does not read them.
enum RavineAccessibilityID {
    // The top bar.
    static let topBar = "ravine.topBar"
    static let topBarOverview = "ravine.topBar.overview"
    static let topBarNewComputer = "ravine.topBar.newComputer"
    static let topBarSecrets = "ravine.topBar.secrets"
    static let topBarJumpTo = "ravine.topBar.jumpTo"
    static let topBarConnection = "ravine.topBar.connection"
    /// The pill that counts the computers without a tab, in the strip's full form.
    static let topBarOthers = "ravine.topBar.others"
    /// The pill of the front computer, in the strip's narrow form.
    static let topBarSwitcher = "ravine.topBar.switcher"

    /// The tab of the computer `id`.
    static func topBarTab(_ id: UInt64) -> String { "ravine.topBar.tab.\(id)" }

    // The floating panels.
    static let panelSecrets = "ravine.panel.secrets"
    static let panelSecretsAdd = "ravine.panel.secrets.add"
    static let panelSecretsClose = "ravine.panel.secrets.close"
    static let panelSecretsNameField = "ravine.panel.secrets.nameField"
    static let panelSecretsValueField = "ravine.panel.secrets.valueField"
    static let panelSecretsHostsField = "ravine.panel.secrets.hostsField"
    static let panelSecretsCancelAdd = "ravine.panel.secrets.cancelAdd"
    static let panelSecretsSubmitAdd = "ravine.panel.secrets.submitAdd"
    static let panelNewComputer = "ravine.panel.newComputer"
    static let panelNewComputerClose = "ravine.panel.newComputer.close"
    static let panelNewComputerNameField = "ravine.panel.newComputer.nameField"
    static let panelNewComputerCancel = "ravine.panel.newComputer.cancel"
    static let panelNewComputerCreate = "ravine.panel.newComputer.create"
    static let panelJumpTo = "ravine.panel.jumpTo"
    static let panelJumpToField = "ravine.panel.jumpTo.field"

    // The layers over the window, and the menu bar panel.
    static let switcherList = "ravine.switcher.list"
    static let toastOverlay = "ravine.toast.overlay"
    static let menuBarDeck = "ravine.menuBar.deck"

    /// Every identifier above but the tabs', which are made per computer.
    static let allStatic: [String] = [
        topBar, topBarOverview, topBarNewComputer, topBarSecrets, topBarJumpTo, topBarConnection,
        topBarOthers, topBarSwitcher,
        panelSecrets, panelSecretsAdd, panelSecretsClose, panelSecretsNameField, panelSecretsValueField,
        panelSecretsHostsField, panelSecretsCancelAdd, panelSecretsSubmitAdd,
        panelNewComputer, panelNewComputerClose, panelNewComputerNameField, panelNewComputerCancel,
        panelNewComputerCreate,
        panelJumpTo, panelJumpToField,
        switcherList, toastOverlay, menuBarDeck,
    ]
}

extension View {
    /// Sets `id` as the accessibility identifier, or an empty one when there is none. One
    /// modifier either way, so the view keeps its identity when `id` comes or goes.
    func accessibilityIdentifier(ifSet id: String?) -> some View {
        accessibilityIdentifier(id ?? "")
    }
}
