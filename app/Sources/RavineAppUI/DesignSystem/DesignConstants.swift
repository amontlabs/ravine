import CoreGraphics

/// Visual tokens for `Ravine.app`.
enum DesignTokens {
    enum Dark {
        static let stage = Swatch(hex: 0x050506)
        static let stageInk = Swatch(hex: 0x8D8F94)
        static let stageInk2 = Swatch(hex: 0xC9CCD2)
        static let stageSel = Swatch(hex: 0x1A1C20)
        static let e0 = Swatch(hex: 0x0B0C0E)
        static let e1 = Swatch(hex: 0x121418)
        static let e2 = Swatch(hex: 0x191C22)
        static let e3 = Swatch(hex: 0x21252D)
        static let e4 = Swatch(hex: 0x2A2F3A)
        static let ink = Swatch(hex: 0xF3F5F8)
        static let ink2 = Swatch(hex: 0xA1A8B5)
        static let ink3 = Swatch(hex: 0x848C9B)
        static let line = Swatch(hex: 0xFFFFFF, alpha: 0.08)
        static let line2 = Swatch(hex: 0xFFFFFF, alpha: 0.14)
        static let clay = Swatch(hex: 0xF07647)
        static let clayWash = Swatch(hex: 0xF07647, alpha: 0.12)
        static let amber = Swatch(hex: 0xE5A835)
        static let amberWash = Swatch(hex: 0xE5A835, alpha: 0.1)
        static let bad = Swatch(hex: 0xF06278)
        static let carmineWash = Swatch(hex: 0xF06278, alpha: 0.1)
        static let dangerBg = Swatch(hex: 0xC2253D)
        static let emerald = Swatch(hex: 0x3DD68C)
        static let mutedRing = Swatch(hex: 0x8A909C)
        static let inv = Swatch(hex: 0xF3F5F8)
        static let invInk = Swatch(hex: 0x121418)
    }

    enum Light {
        static let stage = Swatch(hex: 0xD8D9D6)
        static let stageInk = Swatch(hex: 0x5D636D)
        static let stageInk2 = Swatch(hex: 0x22252B)
        static let stageSel = Swatch(hex: 0xC7C9C6)
        static let e0 = Swatch(hex: 0xEAEBE8)
        static let e1 = Swatch(hex: 0xF5F5F3)
        static let e2 = Swatch(hex: 0xFAFAF8)
        static let e3 = Swatch(hex: 0xFFFFFF)
        static let e4 = Swatch(hex: 0xEEF0F3)
        static let ink = Swatch(hex: 0x111318)
        static let ink2 = Swatch(hex: 0x525965)
        static let ink3 = Swatch(hex: 0x616976)
        static let line = Swatch(hex: 0x111318, alpha: 0.1)
        static let line2 = Swatch(hex: 0x111318, alpha: 0.18)
        static let clay = Swatch(hex: 0xC84F22)
        static let clayWash = Swatch(hex: 0xC84F22, alpha: 0.12)
        static let amber = Swatch(hex: 0x8F5E00)
        static let amberWash = Swatch(hex: 0x8F5E00, alpha: 0.1)
        static let bad = Swatch(hex: 0xB8253A)
        static let carmineWash = Swatch(hex: 0xB8253A, alpha: 0.08)
        static let dangerBg = Swatch(hex: 0xB8253A)
        static let emerald = Swatch(hex: 0x126E3E)
        static let mutedRing = Swatch(hex: 0x687080)
        static let inv = Swatch(hex: 0x111318)
        static let invInk = Swatch(hex: 0xFAFAF8)
    }

    enum Layout {
        static let titlebarHeight: CGFloat = 40
        static let spineHeight: CGFloat = 58
        static let lensbarHeight: CGFloat = 36
        static let overviewLaneHeight: CGFloat = 48
        static let rowHeight: CGFloat = 28
        static let dockWidth: CGFloat = 360
        static let inspectorWidth: CGFloat = 340
        static let spineLeftCapWidth: CGFloat = 158
        static let spineLeftCapNarrowWidth: CGFloat = 142
        static let spineRightCapMinWidth: CGFloat = 420
        static let spineNowWidth: CGFloat = 56
        static let overviewLabelWidth: CGFloat = 216
        static let overviewLabelNarrowWidth: CGFloat = 188
        static let narrowBreakpoint: CGFloat = 1120
        static let extraNarrowBreakpoint: CGFloat = 1024
        static let narrowDockBreakpoint: CGFloat = 1360
        static let minWindowWidth: CGFloat = 960
    }

    enum Radius {
        static let badge: CGFloat = 4
        static let control: CGFloat = 6
        static let apertureButton: CGFloat = 8
        static let window: CGFloat = 10
        static let popover: CGFloat = 10
    }

    enum FontSize {
        static let micro: CGFloat = 10.5
        static let caption: CGFloat = 11.5
        static let small: CGFloat = 12
        static let body: CGFloat = 13
        static let title: CGFloat = 15
        static let display: CGFloat = 17
    }

    enum DarkShadow {
        static let spec: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 0, spread: 0, color: Swatch(hex: 0xFFFFFF, alpha: 0.07))
        ]
        static let lip: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0xFFFFFF, alpha: 0.06))
        ]
        static let contact: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.45))
        ]
        static let primaryLip: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 0, spread: 0, color: Swatch(hex: 0xFFFFFF, alpha: 0.6)),
            ShadowLayer(inset: true, x: 0, y: -1, blur: 0, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.22)),
            ShadowLayer(inset: false, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.45))
        ]
        static let recess: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.4)),
            ShadowLayer(inset: true, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0xFFFFFF, alpha: 0.08))
        ]
        static let pressed: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.45)),
            ShadowLayer(inset: true, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0xFFFFFF, alpha: 0.14))
        ]
        static let shadow: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 28, blur: 70, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.55)),
            ShadowLayer(inset: false, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0xFFFFFF, alpha: 0.07))
        ]
        static let pop: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 18, blur: 48, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.5)),
            ShadowLayer(inset: false, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0xFFFFFF, alpha: 0.09))
        ]
    }

    enum LightShadow {
        static let spec: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 0, spread: 0, color: Swatch(hex: 0xFFFFFF))
        ]
        static let lip: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0x111318, alpha: 0.1)),
            ShadowLayer(inset: false, x: 0, y: 1, blur: 0, spread: 0, color: Swatch(hex: 0x111318, alpha: 0.05))
        ]
        static let contact: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x111318, alpha: 0.06))
        ]
        static let primaryLip: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 0, spread: 0, color: Swatch(hex: 0xFFFFFF, alpha: 0.16)),
            ShadowLayer(inset: true, x: 0, y: -1, blur: 0, spread: 0, color: Swatch(hex: 0x000000, alpha: 0.35)),
            ShadowLayer(inset: false, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x111318, alpha: 0.14))
        ]
        static let recess: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x111318, alpha: 0.07)),
            ShadowLayer(inset: true, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0x111318, alpha: 0.1))
        ]
        static let pressed: [ShadowLayer] = [
            ShadowLayer(inset: true, x: 0, y: 1, blur: 2, spread: 0, color: Swatch(hex: 0x111318, alpha: 0.12)),
            ShadowLayer(inset: true, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0x111318, alpha: 0.18))
        ]
        static let shadow: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 24, blur: 60, spread: 0, color: Swatch(hex: 0x1E222A, alpha: 0.22)),
            ShadowLayer(inset: false, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0x111318, alpha: 0.12))
        ]
        static let pop: [ShadowLayer] = [
            ShadowLayer(inset: false, x: 0, y: 16, blur: 40, spread: 0, color: Swatch(hex: 0x1E222A, alpha: 0.2)),
            ShadowLayer(inset: false, x: 0, y: 0, blur: 0, spread: 1, color: Swatch(hex: 0x111318, alpha: 0.12))
        ]
    }

    enum Fonts {
        static let sansFamilies: [String] = ["Ravine Sans", "IBM Plex Sans", "system", "Helvetica Neue", "Arial"]
        static let monoFamilies: [String] = ["Ravine Mono", "IBM Plex Mono", "system", "SF Mono", "Menlo", "Consolas"]
    }

    enum Motion {
        static let hoverSeconds: Double = 0.12
        static let selectSeconds: Double = 0.18
        static let dockSeconds: Double = 0.24
        /// The control points of the cubic Bézier every transition eases on.
        static let easeCubic: (Double, Double, Double, Double) = (0.22, 1, 0.36, 1)
    }
}

/// Optical geometry constants for `Ravine.app`.
enum DesignGeometry {
    enum BrandMark {
        static let viewBox: CGFloat = 64
        static let hoodPath = "M11.2 29.2C11.2 16.8 19.6 10.4 32 10.4H50.8C51.8 10.4 52.4 11 52.4 12V20.4C52.4 21.4 51.8 22 50.8 22H33.2C26.4 22 22.8 25.2 22.8 31.6V52C22.8 53 22.2 53.6 21.2 53.6H12.8C11.8 53.6 11.2 53 11.2 52V29.2Z"
        static let corePath = "M30 35.2C30 31.6 32.4 29.2 36 29.2H50.8C51.8 29.2 52.4 29.8 52.4 30.8V52C52.4 53 51.8 53.6 50.8 53.6H31.6C30.6 53.6 30 53 30 52V35.2Z"
    }

    enum Aperture {
        static let titlebarSize: CGFloat = 18
        static let overviewLaneSize: CGFloat = 32
        static let spineCapSize: CGFloat = 34
        static let popoverSize: CGFloat = 96

        static let smallMaxPt: CGFloat = 20
        static let largeMinPt: CGFloat = 60

        static let closedGateDeg: Double = 0
        static let limitedGateDeg: Double = 32
        static let openGateDeg: Double = 84

        static let gapArcStartDeg: Double = 136
        static let gapArcEndDeg: Double = 164

        static let stratumBarOffsets: [CGFloat] = [-0.46, 0, 0.46]

        static let reticleModelOffset: CGFloat = -0.5
        static let reticleToolOffset: CGFloat = 0.02
        static let reticleFileOffset: CGFloat = 0.54
        static let receiptMaxSlots: Int = 12

        static let activityWindowSeconds: Double = 300
        static let idleWindowSeconds: Double = 120
        static let pulseSeconds: Double = 0.62
        static let denialFlashSeconds: Double = 0.9
        static let hoverOpenDelaySeconds: Double = 0.11
        static let hoverCloseGraceSeconds: Double = 0.18
    }

    enum GrainBench {
        static let height: CGFloat = 58
        static let padLeft: CGFloat = 6
        static let padRight: CGFloat = 3
        static let railBottom: CGFloat = 16
        static let railBaseline: CGFloat = 11
        static let strataTop: CGFloat = 17
        static let strataCount: Int = 5
        static let stratumPitch: CGFloat = 6
        static let scaleTop: CGFloat = 47
    }

    enum OverviewTimeline {
        static let laneHeight: CGFloat = 48
        static let railOffset: CGFloat = 33
        static let ridgeTopInset: CGFloat = 5
        static let ridgeBinWidth: CGFloat = 1.9
        static let ridgeSmoothRadius: Int = 5
        static let ridgeSmoothWeight: Double = 0.79
        static let ridgePeakFloor: Double = 0.4
        static let ridgeExponent: Double = 0.86
        static let ridgeContourCount: Int = 8
        static let ridgeFillOpacity: Double = 0.09
        static let ridgeCrestOpacity: Double = 0.96
        static let ridgeInnerBaseOpacity: Double = 0.32
        static let ridgeInnerStepOpacity: Double = 0.056
        static let ridgeStrokeWidth: CGFloat = 0.92
        static let railStrokeWidth: CGFloat = 1.25
        static let forkHaloWidth: CGFloat = 4.5
        static let forkStrokeWidth: CGFloat = 1.35
        static let forkMaxElbow: CGFloat = 18
        static let checkpointHitMinY: CGFloat = 27
    }

    enum EpistemicRail {
        static let columnWidth: CGFloat = 12
        static let lineWidth: CGFloat = 2
        static let dotSize: CGFloat = 2
        static let dotPitch: CGFloat = 6
        static let gapBreak: CGFloat = 8
        static let diamondSize: CGFloat = 6
        static let diamondStroke: CGFloat = 1.25
        static let stemWidth: CGFloat = 1
        static let stemGap: CGFloat = 2.5
    }
}

/// UI copy constants for `Ravine.app`.
enum DesignCopy {
    enum Consequence {
        static let stop = "Programs running in it end, and work held only in memory is lost."
        static let restore = "Programs running in it end, and its disk goes back to the checkpoint."
        static let drop = "This cannot be undone."
        static let deleteSecret = "This cannot be undone."
    }

    enum Fork {
        static let limited = "The fork starts in limited mode with no hosts, rules, services or secrets."
        static let closed = "The fork starts in closed mode with no hosts, rules, services or secrets."
    }

    enum Progress {
        static let setUp = "Setting up computer"
        static let start = "Starting"
        static let stop = "Stopping"
        static let pause = "Pausing"
        static let resume = "Resuming"
        static let drop = "Dropping"
        static let mode = "Changing network mode"
        static let allow = "Allowing host"
        static let revoke = "Revoking host"
        static let read = "Turning reading on"
        static let unread = "Turning reading off"
        static let addSecret = "Adding secret"
        static let attach = "Attaching secret"
        static let detach = "Detaching secret"
        static let deleteSecret = "Deleting secret"
        static let checkpoint = "Taking checkpoint"
        static let restore = "Restoring checkpoint"
        static let fork = "Forking"
        static let approve = "Opening link in browser"
        static let deny = "Denying link"
        static let openPort = "Opening port"
        static let closePort = "Closing port"
        static let grantPorts = "Pre-granting"
        static let revokePorts = "Removing pre-grant"
        static let askUnlisted = "Changing asking"
        static let answerAsk = "Answering"
        static let dismissAsk = "Setting aside"
        static let install = "Installing"
        static let enable = "Enabling"
        static let disable = "Disabling"
        static let remove = "Removing"
        static let importExtension = "Importing"
        static let importFiles = "Copying from your Mac"
        static let grantService = "Granting service"
        static let revokeService = "Revoking service"
        static let addServiceRule = "Adding rule"
        static let removeServiceRule = "Removing rule"
    }

    enum StateWord {
        static let running = "Running"
        static let paused = "Paused"
        static let pausedDiskFull = "Paused: disk full"
        static let pausedDiskFailed = "Paused: disk error"
        static let diskFull = "Disk full"
        static let diskFailed = "Disk error"
        static let stopped = "Stopped"
        static let settingUp = "Setting up…"
        static let starting = "Starting…"
        static let restoring = "Restoring…"
        static let stopping = "Stopping…"
        static let dropping = "Dropping…"
        static let notObserved = "Not observed"
    }

    enum Hosts {
        static let title = "Hosts"
        static let readColumn = "Read traffic"
        static let readToggle = "Read traffic for"
        static let readClosed = "Closed: no traffic to read"
        static let notAllowed = "not allowed"
        static let alwaysDenied = "always denied"
        static let removeDeny = "Remove the rule that denies {what}"
        static let everyTool = "every tool"
        static let allow = "Allow"
        static let allowHost = "Allow host"
        static let readHost = "Read traffic"
        static let emptyLimited = "None: the computer reaches no host"
        static let modeServicesOne = "{n} Mac service granted"
        static let modeServicesMany = "{n} Mac services granted"
        static let empty = "None"
        static let attachRead = "Read traffic on"
        static let secretLines = "A secret's value is one line. What you pasted has several, so Ravine left it out."
        static let attachReadWhy = "Ravine swaps the secret in only on traffic it reads."
        static let attachAllow = "Allow"
        static let attachAllowWhy = "Limited mode refuses every host not on the list."
        static let attachClosed = "The network is closed, so the secret reaches no host until you change the mode."
        static let serviceTitle = "Services on this Mac"
        static let serviceWhy = "Off until you grant it. A granted port is reached in every network mode, closed included, and the rules below decide each call."
        static let serviceNone = "None: the computer reaches no program on this Mac"
        static let servicePort = "Port"
        static let serviceName = "Name"
        static let serviceAdd = "Add a service"
        static let serviceGrant = "Grant"
        static let serviceCancel = "Cancel"
        static let serviceConfirm = "Let {computer} reach port {port} on this Mac"
        static let serviceRevoke = "Revoke"
        static let serviceRevokeWhy = "The computer stops reaching this port on your Mac, and calls in flight are cut."
        static let serviceMore = "More"
        static let serviceRulesOne = "1 rule"
        static let serviceRulesMany = "{n} rules"
        static let serviceAllCalls = "All calls"
        static let serviceOnlyRules = "Only the calls its rules allow"
        static let serviceAllCallsWarning = "The computer can ask this service to do anything it supports, including sending your data on, for example through a model that runs in the cloud."
        static let serviceRulesKept = "Rules for this port are here already: {rules}."
        static let serviceNoRules = "No rule allows a call yet, so every call is refused."
        static let serviceAddRule = "Add a rule"
        static let serviceMethod = "Method"
        static let servicePath = "Path starts with"
        static let serviceField = "Field of the body"
        static let serviceValues = "Values, separated by commas"
        static let serviceActionAllow = "Allow"
        static let serviceActionHold = "Hold for my answer"
        static let serviceActionDeny = "Deny"
        static let serviceOpEquals = "is"
        static let serviceOpPrefix = "starts with"
        static let serviceOpSuffix = "ends with"
        static let serviceRemoveRule = "Remove rule"
        static let serviceCallVerdictAllowed = "allowed"
        static let serviceCallVerdictDenied = "refused"
        static let serviceCallVerdictHeld = "held"
        static let serviceNoteHost = "Host sent as {host}"
        static let serviceNoteOrigin = "Origin removed"
    }

    enum Asks {
        static let toggle = "Ask on unlisted hosts"
        static let toggleWhy = "A request to a host not on the list waits for your answer instead of being refused."
        static let toggleLimitedOnly = "Only in limited mode: open reaches every host and closed reaches none."
        static let title = "Held for your answer"
        static let held = "waiting"
        static let notAnswered = "ended unanswered: allow it, and the same request passes when sent again"
        static let answered = "answer sent"
        static let connection = "connection"
        static let allowOnce = "Allow once"
        static let allowOnceWhy = "Lets this request through, once."
        static let allowAndAdd = "Allow & add"
        static let allowAndAddWhy = "Lets it through and adds the host to the list."
        static let deny = "Deny"
        static let denyWhy = "Refuses this request."
        static let alwaysDeny = "Always deny"
        static let alwaysDenyWhy = "Refuses it and every later request to the host."
        static let expired = "The ask changed since you read it: read it again and answer."
        static let dismiss = "Set aside"
        static let dismissWhy = "Closes this line. The same request sent again asks again."
        static let toolAlwaysDenyWhy = "Refuses it and every later call that turns on this tool."
        static let anyToolAlwaysDenyWhy = "Deny every tool on this host."
        static let tool = "tool"
        static let rule = "held by rule"
        static let ruleWhy = "A rule holds it, so Allow & add is not offered."
        static let serviceCall = "call"
        static let serviceOnceOnly = "A call to a service is answered once, Allow once or Deny. Add a rule to decide more than one."
        static let hostOnceOnly = "No rule can hold a host with a name like this, so it is answered once, Allow once or Deny."
    }

    enum Presets {
        static let pick = "Presets"
        static let pickWhy = "Fill the form from an extension"
        static let loading = "Reading presets"
        static let none = "No presets"
        static let imported = "imported"
        static let addHosts = "Add hosts"
        static let clear = "Clear"
        static let listed = "on the list"
        static let signInWarning = "A subscription sign-in: reading it can get the account suspended."
        static let envVar = "Read as"
        static let prefix = "Begins with"
        static let readAnyway = "Read anyway"
        static let keepUnread = "Keep unread"
        static let addUnread = "Add unread"
    }

    enum Extensions {
        static let title = "Extensions"
        static let open = "Extensions"
        static let openWhy = "See every extension Ravine holds"
        static let importFile = "Import…"
        static let importWhy = "Changes no computer until installed"
        static let imported = "Imported. Nothing changes until you install it."
        static let refused = "Refused"
        static let shipped = "shipped"
        static let importedOrigin = "imported"
        static let missing = "missing"
        static let installed = "Installed"
        static let disabled = "Disabled"
        static let notInstalled = "Not installed"
        static let install = "Install"
        static let enable = "Enable"
        static let disable = "Disable"
        static let remove = "Remove"
        static let installWhy = "Adds its hosts and rules here"
        static let enableWhy = "Puts its rules back on this computer"
        static let disableWhy = "Takes its rules off this computer; its hosts stay"
        static let removeWhy = "Deletes the imported extension"
        static let noComputer = "Makes no computer"
        static let on = "On"
        static let grants = "Grants"
        static let changes = "Changes on"
        static let nothingChanges = "Nothing to change"
        static let hostsToAllow = "Hosts allowed"
        static let hostsToRead = "Hosts read"
        static let secretTemplates = "Secret templates"
        static let rules = "Rules"
        static let replaces = "replaces"
        static let decoders = "Reading maps"
        static let panels = "Panels"
        static let files = "Files"
        static let none = "none"
        static let empty = "No extensions"
        static let loading = "Reading extensions"
        static let notRead = "Extensions were not read"
        static let storeRefused = "Imported extensions were not read"
        static let missingWhy = "Its manifest left Ravine; computers still have it"
        static let changedSinceShown = "It changed since you read it. Read it again, then confirm."
        static let pickComputer = "Pick a computer to install on"
        static let openAll = "All extensions"
        static let readAgain = "Read again"
        static let stale = "Not read again"
        static let unreadable = "File not read"
        static let servicePreset = "Asks to reach port {port} on your Mac ({name})"
        static let serviceGrantStep = "Let {computer} reach port {port} on this Mac"
        static let serviceGrantStepWhy = "Enabling does not give this access. You grant it here, as a step of its own."
        static let serviceGrantedAlready = "Granted"
        static let services = "Services"
    }

    enum Imports {
        static let copyIn = "Copy in"
        static let choose = "Choose…"
        static let chooseWhy = "File or folder from your Mac"
        static let onServer = "Ravine copies files in only for a computer on this Mac."
        static let change = "Change…"
        static let remove = "Remove"
        static let removeWhy = "Set up with nothing copied"
        static let ignored = "Git-ignored files"
        static let ignoredWhy = "Send what .gitignore leaves out"
        static let env = "Env files"
        static let envWhy = "Send .env, .env.* and .envrc"
        static let https = "SSH remotes to HTTPS"
        static let httpsWhy = "The computer holds no SSH key"
        static let open = "Import…"
        static let openWhy = "Copy from your Mac, once"
        static let openNotRunning = "Start the computer to import"
        static let title = "Import from your Mac"
        static let from = "From"
        static let to = "To"
        static let home = "~/"
        static let submit = "Import"
        static let destEmpty = "Name where it lands in the home."
        static let destBadName = "Use names separated by /, none of them . or .., none starting with -."
        static let destAbsolute = "Give a path inside the home, without a leading /."
        static let destTooLong = "At most 255 bytes."
        static let destReserved = ".ravine is the import's own folder."
        static let copying = "Copying from your Mac"
        static let inPlace = "in place"
        static let inPlaceWhy = "As the computer reports it"
        static let sentWhy = "Counted by your Mac"
        static let fileOne = "file"
        static let fileMany = "files"
        static let folderOne = "folder"
        static let folderMany = "folders"
        static let linkOne = "link"
        static let linkMany = "links"
        static let nothingSent = "nothing"
        static let leftOnMac = "Left on your Mac"
        static let leftEnvOne = "env file"
        static let leftEnvMany = "env files"
        static let leftEnvWhy = "Turn on Env files to send"
        static let leftIgnoredOne = "Git-ignored"
        static let leftIgnoredMany = "Git-ignored"
        static let leftIgnoredWhy = "Turn on Git-ignored files to send"
        static let leftLinksOne = "link to outside"
        static let leftLinksMany = "links to outside"
        static let leftLinksWhy = "Targets outside the copied folder"
        static let leftSpecialOne = "special file"
        static let leftSpecialMany = "special files"
        static let leftSpecialWhy = "Pipes, sockets, devices, other disks"
        static let leftUnreadableOne = "unreadable"
        static let leftUnreadableMany = "unreadable"
        static let leftUnreadableWhy = "Your Mac could not read them"
        static let ignoredFolder = "Git ignores this folder"
        static let ignoredFolderWhy = "Copied because you chose it"
        static let folderNotOpened = "A folder above could not be opened"
        static let gitOne = "{n} Git repository"
        static let gitMany = "{n} Git repositories"
        static let gitWhy = "Its history (.git) is copied whole"
        static let credentialsOne = "{n} credential removed"
        static let credentialsMany = "{n} credentials removed"
        static let credentialsWhy = "Taken out of copied Git config"
        static let sshKeptOne = "{n} SSH remote"
        static let sshKeptMany = "{n} SSH remotes"
        static let sshKeptWhy = "No SSH key in the computer"
        static let rewrittenOne = "{n} remote to HTTPS"
        static let rewrittenMany = "{n} remotes to HTTPS"
        static let rewrittenWhy = "Rewritten in the copy only"
        static let attempts = "sent {n} times"
        static let attemptsWhy = "An earlier try was cut"
        static let failDestinationExists = "{dest} already exists in the computer: nothing was replaced."
        static let failSourceChanged = "A file changed on your Mac while it was copied: nothing was placed at {dest}. Import again."
        static let failSourceUnreadable = "{source} cannot be read on your Mac: nothing was copied."
        static let failTooLarge = "{source} holds too much to copy: an import takes at most 200,000 items and 16 GiB."
        static let failDiskFull = "The computer's disk has too little room for {source}: nothing was placed."
        static let failNothingToImport = "{source} is itself an env file or Git-ignored: turn on Env files or Git-ignored files to send it."
        static let failUnknown = "Whether the copy is in place at {dest} is not known: look in the computer before you import again."
        static let failNotRunning = "The computer's setup or start did not leave it running, so nothing was copied."
        static let unseen = "Whether the last copy is in place is not known: look in the computer before you import again."
        static let failCopy = "The copy into {dest} failed: nothing was placed."
        static let failSetup = "Nothing was copied: the computer's setup or start failed."
        static let dismiss = "Hide"
        static let dismissWhy = "Hide this line"
    }

    enum Panels {
        static let loading = "Reading panel"
        static let empty = "No calls yet"
        static let notRead = "Panel not read"
        static let more = "more"
        static let moreWhy = "More groups than shown"
        static let moreCapped = "More not shown"
        static let notPriced = "not priced"
        static let stale = "Not read again"
    }

    enum PortKindLabel {
        static let forward = "forward"
        static let oneshot_callback = "callback"
        static let preview = "preview"
    }

    enum Ports {
        static let title = "Ports"
        static let listening = "Listening"
        static let unverified = "Unverified"
        static let unverifiedWhy = "Told by the computer"
        static let preGranted = "Pre-granted"
        static let preGrant = "Pre-grant"
        static let preGrantWhy = "Opens a listener with no click"
        static let preGrantRemove = "Remove pre-grant"
        static let none = "None open"
        static let noneListening = "Nothing listening"
        static let stopped = "Stopped: nothing listed"
        static let paused = "Paused: connections refused"
        static let open = "Open"
        static let openWhy = "Open to your Mac"
        static let onServer = "Open on {host}, port {port}"
        static let onServerWhy = "This port is open on {host}, not on your Mac"
        static let openOnServerWhy = "Open on {host}"
        static let close = "Close port"
        static let copy = "Copy address"
        static let browser = "Open in browser"
        static let preview = "Preview in Ravine"
        static let previewWhy = "Preview through the computer's rules"
        static let previewBusy = "Preview opening or closing"
        static let previewUnguarded = "Some lookups may skip this computer's rules"
        static let previewShared = "Other programs on this Mac can use this preview until the computer restarts"
        static let previewNotLoaded = "Not loaded"
        static let previewRulesFailedShort = "Not loaded: content rules failed"
        static let previewNoAnswerShort = "Not loaded: nothing answers"
        static let previewNoListener = "Not loaded: nothing answers on port {port}"
        static let previewFailedTitle = "The page didn't load"
        static let previewNoAnswer = "{host} didn't answer. Check that its server is still running in the computer."
        static let previewEmptyAnswer = "The server answered {status} with an empty page."
        static let previewOutside = "The page goes to {host}. Preview only opens ports of this computer."
        static let previewNotAPage = "The server sent a file Preview can't show."
        static let previewStopped = "The page stopped unexpectedly."
        static let previewRulesFailed = "Ravine couldn't set up the rules that keep this page inside the computer."
        static let previewRetry = "Try again"
        static let loopback = "loopback"
        static let loopbackWhy = "Loopback only; bridged once open"
        static let gone = "no listener"
        static let goneWhy = "Nothing listens now; still open"
        static let byPreGrant = "pre-granted"
        static let byPreGrantWhy = "Opened by your pre-grant"
        static let byLink = "sign-in"
        static let byLinkWhy = "Opened by a sign-in link"
        static let callbackWhy = "Waits for one sign-in"
        static let more = "more"
        static let fewer = "Fewer"
        static let rangePlaceholder = "3000 or 5170–5180"
        static let refused = "Refused: ports are 1024–65535"
        static let overlap = "Refused: already pre-granted"
        static let proxyWhy = "Carries previews through the computer's rules"
    }

    enum Onboarding {
        static let hostsTitle = "Servers"
        static let back = "Servers"
        static let thisMac = "This Mac"
        static let addHost = "Add server"
        static let listUnread = "Ravine cannot read its list of servers."
        static let listUnreadFix = "{why}. No server can be added or removed until you correct {path} or move it away. Then quit Ravine and open it again. If you moved the file, add your servers again."
        static let listUnsaved = "Ravine could not save its list of servers."
        static let listUnsavedFix = "{why}. Check that the disk is not full and that you can write in {folder}."
        static let hostsEmpty = "Add a Linux server or Mac over SSH."
        static let updatingBadge = "Updating…"
        static let updateMacBadge = "Update Mac app"
        static let rowAddress = "Address"
        static let rowSystem = "System"
        static let rowRavine = "Ravine"
        static let rowSecrets = "Secrets"
        static let rowAccess = "Access"
        static let accessNote = "Any SSH key allowed on {target}."
        static let secretsRoot = "Stored on {host}. Root there can read them."
        static let secretsKeychain = "Stored in {host}'s Keychain."
        static let updatingNote = "Updating to {version}. Running computers stay up."
        static let hostNewer = "Update Ravine on this Mac ({localVersion} → {remoteVersion}). ssh still works."
        static let hostUnreachable = "ssh {target} failed or refused your key."
        static let outsideRavineHint = "Check that ssh {target} works from your terminal."
        static let growStore = "Grow store"
        static let growStoreWhy = "Run in your terminal:"
        static let removeHost = "Remove server"
        static let removeHostAsk = "Remove {host}?"
        static let removeHostWhy = "Remove from this Mac leaves Ravine and its computers on {host}. Uninstall also removes Ravine's programs and service on {host} (keeps data)."
        static let removeFromMac = "Remove from this Mac"
        static let removeAndUninstall = "Uninstall and remove"
        static let uninstalling = "Uninstalling Ravine on {host}…"
        static let cancel = "Cancel"
        static let copy = "Copy"
        static let copied = "Copied"
        static let stepAddress = "Address"
        static let stepCheck = "Check"
        static let stepInstall = "Install"
        static let stepReady = "Ready"
        static let targetField = "SSH address"
        static let targetPlaceholder = "user@server"
        static let nameField = "Name"
        static let dataFolderField = "Data folder"
        static let dataFolderPlaceholder = "Default (~/.local/share/ravine)"
        static let options = "Options"
        static let checkChangesNothing = "Read-only check."
        static let checkHost = "Check"
        static let checkAgain = "Check again"
        static let editAddress = "Back"
        static let checkingHost = "Checking {target}…"
        static let planReadyTitle = "{host} is ready"
        static let planReadyDetail = "Sends Ravine {version} and the VM runtime from this Mac to ~/.local. No root, no downloads on {host}."
        static let planChecked = "Checked"
        static let planAdds = "Files"
        static let installAndAdd = "Install and add"
        static let rootStepTitle = "Root needed on {host}"
        static let rootStepWhy = "Run as root on {host}, then check again."
        static let changeStepTitle = "{host} needs a change first"
        static let changeStepThen = "Then check again."
        static let planInstalledTitle = "Ravine {version} is on {host}"
        static let planInstalledDetail = "Signs this Mac's key so ssh reaches existing computers."
        static let addHostOnly = "Add server"
        static let planOtherVersionTitle = "{host} runs Ravine {remoteVersion}"
        static let planOtherVersionDetail = "Updates {host} to {localVersion} in place. Running computers stay up."
        static let updateAndAdd = "Update and add"
        static let planNewerTitle = "{host} runs Ravine {remoteVersion}"
        static let sendingTitle = "Installing on {host}"
        static let sendingPrograms = "Programs"
        static let sendingRuntime = "VM runtime"
        static let sendingStart = "User service"
        static let failHashTitle = "SHA-256 mismatch"
        static let failHashDetail = "{file} failed verification. Nothing installed on {host}."
        static let failStartTitle = "Engine failed to start"
        static let failStartDetail = "Read the service log on {host}:"
        static let tryAgain = "Try again"
        static let hostLiveTitle = "{host} is live"
        static let hostLiveDetail = "Secrets on {host} are stored there; root on {host} can read them."
        static let openHost = "Open {host}"
        static let done = "Done"
        static let sshTitle = "SSH"
        static let enableSsh = "Enable SSH"
        static let enableSshWhy = "Adds one Include line to ~/.ssh/config."
        static let sshEnabled = "Enabled"
        static let sshTurnOff = "Turn off"
        static let sshAbsent = "Off"
        static let sshManualTitle = "Edit ~/.ssh/config"
        static let sshManualWhy = "~/.ssh/config is a symlink. Add this line at the top:"
        static let sshFallback = "Command without enabling"
        static let sshDetails = "SSH details"
        static let cliTitle = "Command line"
        static let installCli = "Install CLI"
        static let cliAbsent = "Not linked"
        static let cliWhy = "Links /opt/homebrew/bin/ravine to Ravine.app."
        static let cliLinked = "Linked at /opt/homebrew/bin/ravine"
        static let cliRemove = "Remove link"
        static let cliFileInWay = "/opt/homebrew/bin/ravine already exists. Left untouched."
    }

    enum EpistemicBadge {
        static let report = "UNVERIFIED REPORT"
        static let gap = "RECORD GAP"
        static let unreadable = "UNREADABLE LINE"
        static let verifyFailed = "VERIFY FAILED"
        static let noPlainHost = "NO PLAIN HOST"
    }

    enum KindLabel {
        static let modelCall = "Model"
        static let toolCall = "Tool"
        static let fileChange = "File"
        static let hostReached = "Host"
        static let report = "Report"
        static let control = "Control"
        static let gap = "Gap"
        static let unreadable = "—"
    }

    enum Shortcut {
        static let jumpTo = "⌘K"
        static let secrets = "⌘5"
        static let recordLens = "1"
        static let diffLens = "2"
        static let networkLens = "3"
        static let trafficLens = "4"
        static let boundary = "B"
        static let toggleReceipt = "R"
        static let takeCheckpoint = "T"
        static let filter = "F"
        static let jumpLatest = "G"
    }

    static let strata: [String] = ["Model", "Tool", "File", "Host", "Report"]
}
