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
    static let topBarSwitcher = "ravine.topBar.switcher"
    static let topBarWaiting = "ravine.topBar.waiting"
    static let topBarSshCopy = "ravine.topBar.sshCopy"
    static let topBarSshPopover = "ravine.topBar.sshPopover"

    // The overview.
    static let overviewMode = "ravine.overview.mode"
    static let overviewNewComputer = "ravine.overview.newComputer"
    static let overviewForkName = "ravine.overview.fork.name"
    static let overviewHistory = "ravine.overview.history"
    static let overviewHistoryFold = "ravine.overview.history.fold"
    static let overviewHistoryFilter = "ravine.overview.history.filter"
    static let overviewHistorySearch = "ravine.overview.history.search"

    // Docks and forms.
    static let dockSecrets = "ravine.dock.secrets"
    static let dockBoundary = "ravine.dock.boundary"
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
    static let panelNewComputerProgress = "ravine.panel.newComputer.progress"
    static let panelNewComputerCopyIn = "ravine.panel.newComputer.copyIn"
    static let panelNewComputerCopyInChoose = "ravine.panel.newComputer.copyIn.choose"
    static let panelNewComputerCopyInRemove = "ravine.panel.newComputer.copyIn.remove"
    static let panelNewComputerCopyInIgnored = "ravine.panel.newComputer.copyIn.includeIgnored"
    static let panelNewComputerCopyInEnv = "ravine.panel.newComputer.copyIn.includeEnv"
    static let panelNewComputerCopyInHttps = "ravine.panel.newComputer.copyIn.httpsRemotes"
    static let panelNewComputerCopyInProgress = "ravine.panel.newComputer.copyIn.progress"
    static let panelImport = "ravine.panel.import"
    static let panelImportOpen = "ravine.panel.import.open"
    static let panelImportChoose = "ravine.panel.import.choose"
    static let panelImportRemove = "ravine.panel.import.remove"
    static let panelImportDestField = "ravine.panel.import.destField"
    static let panelImportIgnored = "ravine.panel.import.includeIgnored"
    static let panelImportEnv = "ravine.panel.import.includeEnv"
    static let panelImportHttps = "ravine.panel.import.httpsRemotes"
    static let panelImportSubmit = "ravine.panel.import.submit"
    static let importLine = "ravine.import.line"
    static let importLineHide = "ravine.import.line.hide"
    static let panelJumpTo = "ravine.panel.jumpTo"
    static let panelJumpToField = "ravine.panel.jumpTo.field"
    static let panelExtensions = "ravine.panel.extensions"
    static let panelHosts = "ravine.panel.hosts"
    static let panelHostsClose = "ravine.panel.hosts.close"
    static let panelHostsBack = "ravine.panel.hosts.back"
    static let panelHostsThisMac = "ravine.panel.hosts.thisMac"
    static let panelHostsAddServer = "ravine.panel.hosts.addServer"
    static let panelHostsNameField = "ravine.panel.hosts.nameField"
    static let panelHostsTargetField = "ravine.panel.hosts.targetField"
    static let panelHostsDataDirField = "ravine.panel.hosts.dataDirField"
    static let panelHostsAdd = "ravine.panel.hosts.add"
    static let panelHostsRemove = "ravine.panel.hosts.remove"
    static let panelHostsRemoveFromMac = "ravine.panel.hosts.removeFromMac"
    static let panelHostsUninstall = "ravine.panel.hosts.uninstall"
    static let panelHostsGrowStore = "ravine.panel.hosts.growStore"
    static let panelHostsGrowSize = "ravine.panel.hosts.growSize"
    static let panelHostsInstallAndAdd = "ravine.panel.hosts.installAndAdd"
    static let panelHostsCheckAgain = "ravine.panel.hosts.checkAgain"
    static let panelHostsOpenHost = "ravine.panel.hosts.openHost"
    static let panelHostsEnableSsh = "ravine.panel.hosts.enableSsh"
    static let panelHostsDisableSsh = "ravine.panel.hosts.disableSsh"
    static let panelHostsInstallCli = "ravine.panel.hosts.installCli"
    static let panelHostsRemoveCli = "ravine.panel.hosts.removeCli"
    static let hostSidebar = "ravine.hosts.sidebar"
    static let hostSidebarManage = "ravine.hosts.sidebar.manage"
    static let panelNewComputerHostPicker = "ravine.panel.newComputer.hostPicker"
    static let panelNewComputerSource = "ravine.panel.newComputer.source"
    static let panelNewComputerRecipeSummary = "ravine.panel.newComputer.recipeSummary"
    static let panelNewComputerRecipeFailure = "ravine.panel.newComputer.recipeFailure"
    static let secretsRootDisclosure = "ravine.dock.secrets.rootDisclosure"
    static let panelExtensionsClose = "ravine.panel.extensions.close"
    static let panelExtensionsImport = "ravine.panel.extensions.import"
    static let panelExtensionsSignInWarning = "ravine.panel.extensions.signInWarning"
    static let boundaryExtensionsOpen = "ravine.dock.boundary.extensions"
    static let boundaryServicePort = "ravine.dock.boundary.service.port"
    static let boundaryServiceName = "ravine.dock.boundary.service.name"
    static let boundaryServiceAdd = "ravine.dock.boundary.service.add"
    static let boundaryServiceConfirm = "ravine.dock.boundary.service.confirm"
    static let boundaryServiceGrant = "ravine.dock.boundary.service.grant"
    static let boundaryPortsGrantField = "ravine.dock.boundary.ports.grantField"
    /// An open port of the computer by its guest port; 0 is the preview proxy.
    static func boundaryPort(_ guestPort: UInt16) -> String { "ravine.dock.boundary.port.\(guestPort)" }
    /// A port the computer reports it listens on.
    static func boundaryListener(_ port: UInt16) -> String { "ravine.dock.boundary.listener.\(port)" }
    static let previewWindow = "ravine.preview.window"
    static let previewFailure = "ravine.preview.failure"
    static let previewRetry = "ravine.preview.retry"

    // The layers over the window, and the menu bar panel.
    static let switcherList = "ravine.switcher.list"
    static let toastOverlay = "ravine.toast.overlay"
    static let menuBarDeck = "ravine.menuBar.deck"
    static let settingsWindow = "ravine.settings"

    /// Every static identifier of a shell control.
    static let allStatic: [String] = [
        topBar, topBarOverview, topBarNewComputer, topBarSecrets, topBarJumpTo,
        topBarSwitcher, topBarWaiting, topBarSshCopy, topBarSshPopover,
        overviewMode, overviewNewComputer, overviewForkName,
        overviewHistory, overviewHistoryFold, overviewHistoryFilter, overviewHistorySearch,
        dockSecrets, dockBoundary, panelSecretsAdd, panelSecretsClose, panelSecretsNameField, panelSecretsValueField,
        panelSecretsHostsField, panelSecretsCancelAdd, panelSecretsSubmitAdd,
        panelNewComputer, panelNewComputerClose, panelNewComputerNameField, panelNewComputerCancel,
        panelNewComputerCreate, panelNewComputerProgress,
        panelNewComputerCopyIn, panelNewComputerCopyInChoose, panelNewComputerCopyInRemove, panelNewComputerCopyInIgnored,
        panelNewComputerCopyInEnv, panelNewComputerCopyInHttps, panelNewComputerCopyInProgress,
        panelImport, panelImportOpen, panelImportChoose, panelImportRemove, panelImportDestField, panelImportIgnored,
        panelImportEnv, panelImportHttps, panelImportSubmit, importLine, importLineHide,
        panelJumpTo, panelJumpToField,
        panelExtensions, panelExtensionsClose, panelExtensionsImport, panelExtensionsSignInWarning,
        panelHosts, panelHostsClose, panelHostsBack, panelHostsThisMac, panelHostsAddServer,
        panelHostsNameField, panelHostsTargetField, panelHostsDataDirField, panelHostsAdd,
        panelHostsRemove, panelHostsRemoveFromMac, panelHostsUninstall, panelHostsGrowStore, panelHostsGrowSize,
        panelHostsInstallAndAdd, panelHostsCheckAgain, panelHostsOpenHost,
        panelHostsEnableSsh, panelHostsDisableSsh, panelHostsInstallCli, panelHostsRemoveCli,
        hostSidebar, hostSidebarManage, panelNewComputerHostPicker,
        panelNewComputerSource, panelNewComputerRecipeSummary, panelNewComputerRecipeFailure,
        secretsRootDisclosure, boundaryExtensionsOpen,
        boundaryServicePort, boundaryServiceName, boundaryServiceAdd, boundaryServiceConfirm, boundaryServiceGrant,
        boundaryPortsGrantField, previewWindow, previewFailure, previewRetry,
        switcherList, toastOverlay, menuBarDeck, settingsWindow,
    ]
}
