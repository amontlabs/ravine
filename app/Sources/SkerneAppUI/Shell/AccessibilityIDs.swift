import SwiftUI

/// The accessibility identifiers of the shell's controls, in one place. Tools that drive the app
/// and tests find a control by its identifier, which stays the same whatever the control shows
/// or wherever it is. VoiceOver does not read them.
enum SkerneAccessibilityID {
    // The top bar.
    static let topBar = "skerne.topBar"
    static let topBarOverview = "skerne.topBar.overview"
    static let topBarNewComputer = "skerne.topBar.newComputer"
    static let topBarSecrets = "skerne.topBar.secrets"
    static let topBarJumpTo = "skerne.topBar.jumpTo"
    static let topBarConnection = "skerne.topBar.connection"
    /// The pill that counts the computers without a tab, in the strip's full form.
    static let topBarOthers = "skerne.topBar.others"
    /// The pill of the front computer, in the strip's narrow form.
    static let topBarSwitcher = "skerne.topBar.switcher"

    /// The tab of the computer `id`.
    static func topBarTab(_ id: UInt64) -> String { "skerne.topBar.tab.\(id)" }

    // The floating panels.
    static let panelSecrets = "skerne.panel.secrets"
    static let panelSecretsAdd = "skerne.panel.secrets.add"
    static let panelSecretsClose = "skerne.panel.secrets.close"
    static let panelSecretsNameField = "skerne.panel.secrets.nameField"
    static let panelSecretsValueField = "skerne.panel.secrets.valueField"
    static let panelSecretsHostsField = "skerne.panel.secrets.hostsField"
    static let panelSecretsCancelAdd = "skerne.panel.secrets.cancelAdd"
    static let panelSecretsSubmitAdd = "skerne.panel.secrets.submitAdd"
    static let panelNewComputer = "skerne.panel.newComputer"
    static let panelNewComputerClose = "skerne.panel.newComputer.close"
    static let panelNewComputerNameField = "skerne.panel.newComputer.nameField"
    static let panelNewComputerCancel = "skerne.panel.newComputer.cancel"
    static let panelNewComputerCreate = "skerne.panel.newComputer.create"
    static let panelJumpTo = "skerne.panel.jumpTo"
    static let panelJumpToField = "skerne.panel.jumpTo.field"

    // The layers over the window, and the menu bar panel.
    static let switcherList = "skerne.switcher.list"
    static let toastOverlay = "skerne.toast.overlay"
    static let menuBarDeck = "skerne.menuBar.deck"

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
