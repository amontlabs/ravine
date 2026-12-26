import RavineClient

/// Every change the person can ask for from the app: one mutating call of the engine each.
public enum UserAction: Sendable {
    case setUpComputer(name: String, networkMode: NetworkMode)
    /// Sets a computer up, then starts it and copies `copyIn` from the Mac into it, once.
    case setUpComputerWithCopyIn(name: String, networkMode: NetworkMode, copyIn: ImportSpec)
    /// Copies a file or folder of the Mac into a running computer, once.
    case importFiles(computer: UInt64, spec: ImportSpec)
    case start(computer: UInt64)
    case stop(computer: UInt64)
    case pause(computer: UInt64)
    case resume(computer: UInt64)
    case drop(computer: UInt64)
    case setNetworkMode(computer: UInt64, mode: NetworkMode)
    case allowHost(computer: UInt64, host: String)
    case revokeHost(computer: UInt64, host: String)
    /// Turns on reading of the host's encrypted traffic on the computer, in every mode.
    case readHost(computer: UInt64, host: String)
    case unreadHost(computer: UInt64, host: String)
    /// The value is wiped once it is handed to the engine, whatever the outcome.
    case addSecret(name: String, allowedHosts: [String], value: SecretBytes)
    case attachSecret(secret: UInt64, computer: UInt64, envVar: String)
    case detachSecret(secret: UInt64, computer: UInt64)
    case deleteSecret(secret: UInt64)
    case createCheckpoint(computer: UInt64, name: String? = nil)
    case restoreCheckpoint(computer: UInt64, checkpoint: UInt64)
    case fork(computer: UInt64, checkpoint: UInt64, name: String)
    case approveLink(link: UInt64)
    case denyLink(link: UInt64)
    /// A forward of `guestPort`, or with kind `preview` and guest port 0 the computer's preview proxy.
    case openPort(computer: UInt64, guestPort: UInt16, kind: PortKind)
    case closePort(port: UInt64)
    /// Pre-grants ports `first` through `last` of the computer: a listener there opens with no click.
    case grantPorts(computer: UInt64, first: UInt16, last: UInt16)
    case revokePorts(computer: UInt64, first: UInt16, last: UInt16)
    /// Turns on or off, for the computer in limited mode, holding a request to a host it does
    /// not list for your answer rather than refusing it at once.
    case setAskUnlisted(computer: UInt64, on: Bool)
    /// Answers a line of the computer's open ask, as it was at `revision`: the engine refuses an
    /// answer given to an ask that changed since.
    case answerAsk(computer: UInt64, fingerprint: String, line: UInt32, action: AskAction, revision: UInt64)
    /// Sets aside a line of the computer's ask whose request ended unanswered, or whose answer
    /// was never confirmed spent: it closes, and the same request sent again opens a new line.
    case dismissAsk(computer: UInt64, fingerprint: String, line: UInt32)
    /// Installs an extension on the computer the first time, confirming the grants of the
    /// inspection shown under `shownDigest`: the engine refuses a manifest changed since.
    case installExtension(computer: UInt64, id: String, shownDigest: String)
    /// Turns an installed extension's rules back on, confirming the grants shown.
    case enableExtension(computer: UInt64, id: String, shownDigest: String)
    /// Takes an installed extension's rules off the computer; its hosts stay.
    case disableExtension(computer: UInt64, id: String)
    /// Removes an imported extension that no computer has enabled.
    case removeExtension(id: String)
    /// Grants the computer a channel to `127.0.0.1:port` of this Mac, under the label `name`
    /// (`host-service-channel`). Never an effect of enabling an extension: it is its own step.
    case grantService(computer: UInt64, port: UInt16, name: String)
    /// Takes the computer's channel to that port back.
    case revokeService(computer: UInt64, port: UInt16)
    /// Adds a rule of a service: `rule.service` is its port, and it names no host.
    case addServiceRule(computer: UInt64, rule: Rule)
    /// Removes a rule by its id: one of a service, or one that decides a host.
    case removeServiceRule(computer: UInt64, id: String)

    /// Which action it is, without any value it carries.
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case setUpComputer, setUpComputerWithCopyIn, start, stop, pause, resume, drop, importFiles
        case setNetworkMode, allowHost, revokeHost, readHost, unreadHost
        case addSecret, attachSecret, detachSecret, deleteSecret
        case createCheckpoint, restoreCheckpoint, fork
        case approveLink, denyLink, openPort, closePort, grantPorts, revokePorts
        case setAskUnlisted, answerAsk, dismissAsk
        case installExtension, enableExtension, disableExtension, removeExtension
        case grantService, revokeService, addServiceRule, removeServiceRule
    }

    public var kind: Kind {
        switch self {
        case .setUpComputer: .setUpComputer
        case .setUpComputerWithCopyIn: .setUpComputerWithCopyIn
        case .importFiles: .importFiles
        case .start: .start
        case .stop: .stop
        case .pause: .pause
        case .resume: .resume
        case .drop: .drop
        case .setNetworkMode: .setNetworkMode
        case .allowHost: .allowHost
        case .revokeHost: .revokeHost
        case .readHost: .readHost
        case .unreadHost: .unreadHost
        case .addSecret: .addSecret
        case .attachSecret: .attachSecret
        case .detachSecret: .detachSecret
        case .deleteSecret: .deleteSecret
        case .createCheckpoint: .createCheckpoint
        case .restoreCheckpoint: .restoreCheckpoint
        case .fork: .fork
        case .approveLink: .approveLink
        case .denyLink: .denyLink
        case .openPort: .openPort
        case .closePort: .closePort
        case .grantPorts: .grantPorts
        case .revokePorts: .revokePorts
        case .setAskUnlisted: .setAskUnlisted
        case .answerAsk: .answerAsk
        case .dismissAsk: .dismissAsk
        case .installExtension: .installExtension
        case .enableExtension: .enableExtension
        case .disableExtension: .disableExtension
        case .removeExtension: .removeExtension
        case .grantService: .grantService
        case .revokeService: .revokeService
        case .addServiceRule: .addServiceRule
        case .removeServiceRule: .removeServiceRule
        }
    }

    public var ghostIntent: GhostIntent? { ghostIntent(closingGuestPort: nil) }

    func ghostIntent(closingGuestPort: UInt16?, revokedHost: String? = nil) -> GhostIntent? {
        switch self {
        case .setNetworkMode(_, let mode): .setNetworkMode(mode)
        case .allowHost(_, let host): .allowHost(host)
        case .revokeHost(_, let host): .revokeHost(host)
        case .readHost(_, let host): .readHost(host)
        case .unreadHost(_, let host): .unreadHost(host)
        case .openPort(_, let port, let kind): .openPort(guestPort: port, kind: kind)
        case .closePort: closingGuestPort.map { .closePort(guestPort: $0) }
        case .grantPorts(_, let first, let last): .grantPorts(first: first, last: last)
        case .revokePorts(_, let first, let last): .revokePorts(first: first, last: last)
        case .attachSecret(let secret, _, let env): .attachSecret(secretId: secret, envVar: env)
        case .detachSecret(let secret, _): .detachSecret(secretId: secret)
        case .addSecret(let name, let hosts, _): .addSecret(name: name, allowedHosts: hosts)
        case .deleteSecret(let secret): .deleteSecret(secretId: secret)
        case .setUpComputer(let name, let mode), .setUpComputerWithCopyIn(let name, let mode, _):
            .setUpComputer(name: name, mode: mode)
        case .fork(let source, let checkpoint, let name):
            .forkComputer(sourceComputer: source, checkpoint: checkpoint, name: name)
        case .createCheckpoint(_, let name): .createCheckpoint(name: name)
        case .restoreCheckpoint(_, let checkpoint): .restoreCheckpoint(checkpoint: checkpoint)
        case .grantService(_, let port, let name): .grantService(port: port, name: name)
        case .revokeService(_, let port): .revokeService(port: port)
        case .addServiceRule(_, let rule): .addServiceRule(rule)
        case .removeServiceRule(_, let id): .removeServiceRule(id: id, host: revokedHost)
        case .start, .stop, .pause, .resume, .drop: .lifecycle(kind)
        case .approveLink, .denyLink, .setAskUnlisted, .answerAsk, .dismissAsk, .installExtension, .enableExtension,
             .disableExtension, .removeExtension, .importFiles: nil
        }
    }

    /// What the action acts on: one action at a time per key.
    public var key: ActionKey {
        switch self {
        case .start(let c), .stop(let c), .pause(let c), .resume(let c), .drop(let c), .importFiles(let c, _):
            .computer(c)
        case .createCheckpoint(let c, _), .restoreCheckpoint(let c, _):
            .computer(c)
        case .setUpComputer(let name, _), .setUpComputerWithCopyIn(let name, _, _), .fork(_, _, let name):
            .newComputer(name: name)
        case .setNetworkMode(let c, _):
            .networkMode(computer: c)
        case .allowHost(let c, let host), .revokeHost(let c, let host), .readHost(let c, let host),
             .unreadHost(let c, let host):
            .host(computer: c, host: host)
        case .addSecret(let name, _, _):
            .newSecret(name: name)
        case .attachSecret(let s, let c, _), .detachSecret(let s, let c):
            .attachment(secret: s, computer: c)
        case .deleteSecret(let s):
            .secret(s)
        case .approveLink(let l), .denyLink(let l):
            .link(l)
        case .openPort(let c, let port, _):
            .newPort(computer: c, guestPort: port)
        case .closePort(let p):
            .port(p)
        case .grantPorts(let c, let first, let last), .revokePorts(let c, let first, let last):
            .portGrant(computer: c, first: first, last: last)
        case .setAskUnlisted(let c, _):
            .askUnlisted(computer: c)
        case .answerAsk(let c, _, let line, _, _), .dismissAsk(let c, _, let line):
            .askLine(computer: c, line: line)
        case .installExtension(let c, let id, _), .enableExtension(let c, let id, _), .disableExtension(let c, let id):
            .extensionOn(computer: c, id: id)
        case .removeExtension(let id):
            .extension(id: id)
        case .grantService(let c, let port, _), .revokeService(let c, let port):
            .service(computer: c, port: port)
        case .addServiceRule(let c, let rule):
            .serviceRule(computer: c, id: rule.id)
        case .removeServiceRule(let c, let id):
            .serviceRule(computer: c, id: id)
        }
    }

    /// Makes the call. Blocks: run it off the main actor.
    func call(on client: any RavineClientProtocol) throws(RavineError) -> RavineAcceptedResult {
        switch self {
        case .setUpComputer(let name, let mode): try client.computersSetup(name: name, networkMode: mode)
        case .setUpComputerWithCopyIn(let name, let mode, let copyIn):
            try client.computersSetup(name: name, networkMode: mode, copyIn: copyIn)
        case .importFiles(let c, let spec): try client.computersImport(computer: c, spec: spec)
        case .start(let c): try client.computersStart(computer: c)
        case .stop(let c): try client.computersStop(computer: c)
        case .pause(let c): try client.computersPause(computer: c)
        case .resume(let c): try client.computersResume(computer: c)
        case .drop(let c): try client.computersDrop(computer: c)
        case .setNetworkMode(let c, let mode): try client.networkSetMode(computer: c, mode: mode)
        case .allowHost(let c, let host): try client.networkAllowHost(computer: c, host: host)
        case .revokeHost(let c, let host): try client.networkRevokeHost(computer: c, host: host)
        case .readHost(let c, let host): try client.networkReadHost(computer: c, host: host)
        case .unreadHost(let c, let host): try client.networkUnreadHost(computer: c, host: host)
        case .addSecret(let name, let hosts, let value): try client.secretsAdd(name: name, allowedHosts: hosts, value: value)
        case .attachSecret(let s, let c, let env): try client.secretsAttach(secret: s, computer: c, envVar: env)
        case .detachSecret(let s, let c): try client.secretsDetach(secret: s, computer: c)
        case .deleteSecret(let s): try client.secretsDelete(secret: s)
        case .createCheckpoint(let c, let name): try client.checkpointsCreate(computer: c, label: name)
        case .restoreCheckpoint(let c, let cp): try client.checkpointsRestore(computer: c, checkpoint: cp)
        case .fork(let c, let cp, let name): try client.checkpointsFork(computer: c, checkpoint: cp, name: name)
        case .approveLink(let l): try client.linksApprove(link: l)
        case .denyLink(let l): try client.linksDeny(link: l)
        case .openPort(let c, let port, let kind): try client.portsOpen(computer: c, guestPort: port, kind: kind)
        case .closePort(let p): try client.portsClose(port: p)
        case .grantPorts(let c, let first, let last): try client.portsGrant(computer: c, first: first, last: last)
        case .revokePorts(let c, let first, let last): try client.portsRevoke(computer: c, first: first, last: last)
        case .setAskUnlisted(let c, let on): try client.networkAskUnlisted(computer: c, on: on)
        case .answerAsk(let c, let fingerprint, let line, let action, let revision):
            try client.networkAnswerAsk(computer: c, fingerprint: fingerprint, line: line, action: action, revision: revision)
        case .dismissAsk(let c, let fingerprint, let line):
            try client.networkDismissAsk(computer: c, fingerprint: fingerprint, line: line)
        case .installExtension(let c, let id, let digest):
            try client.extensionsInstall(computer: c, id: id, shownDigest: digest)
        case .enableExtension(let c, let id, let digest):
            try client.extensionsEnable(computer: c, id: id, shownDigest: digest)
        case .disableExtension(let c, let id):
            try client.extensionsDisable(computer: c, id: id)
        case .removeExtension(let id):
            try client.extensionsRemove(id: id)
        case .grantService(let c, let port, let name): try client.networkGrantService(computer: c, port: port, name: name)
        case .revokeService(let c, let port): try client.networkRevokeService(computer: c, port: port)
        case .addServiceRule(let c, let rule): try client.networkAddRule(computer: c, rule: rule)
        case .removeServiceRule(let c, let id): try client.networkRemoveRule(computer: c, id: id)
        }
    }

    /// The secret's value the action holds, if any.
    var secretValue: SecretBytes? {
        if case .addSecret(_, _, let value) = self { return value }
        return nil
    }

    /// Wipes a secret's value the action holds: once its call returned, or when it is not sent.
    public func discard() {
        if case .addSecret(_, _, let value) = self { value.wipe() }
    }

    /// Whether the action names something of the engine by its number: a computer, a secret, a
    /// checkpoint, a link or a port. Numbers belong to one history: a rebuilt engine numbers
    /// from 1 again, so the same number names another thing there. Setting up a computer and
    /// adding a secret name only what they make. Every case is named here, so a new one is
    /// classed when it is added.
    public var namesByNumber: Bool {
        switch self {
        case .setUpComputer, .setUpComputerWithCopyIn, .addSecret, .removeExtension:
            false
        case .importFiles, .start, .stop, .pause, .resume, .drop, .setNetworkMode, .allowHost, .revokeHost, .readHost, .unreadHost,
             .attachSecret, .detachSecret, .deleteSecret, .createCheckpoint, .restoreCheckpoint, .fork, .approveLink, .denyLink, .openPort, .closePort, .grantPorts, .revokePorts,
             .setAskUnlisted, .answerAsk, .dismissAsk, .installExtension, .enableExtension, .disableExtension,
             .grantService, .revokeService, .addServiceRule, .removeServiceRule:
            true
        }
    }
}

extension RuleAction {
    /// What a rule does, as a sentence says it: "a rule that allows pypi.org".
    public var verb: String {
        switch self {
        case .allow: "allows"
        case .hold: "holds for your answer"
        case .deny: "denies"
        }
    }
}

extension AskAction {
    /// The answer as its button says it.
    public var title: String {
        switch self {
        case .allowOnce: "Allow once"
        case .allowAndAdd: "Allow & add"
        case .deny: "Deny"
        case .alwaysDeny: "Always deny"
        }
    }
}

extension UserAction.Kind {
    /// Whether it ends or erases something that cannot be undone (`kinds-of-action-v2`).
    public var isDestructive: Bool {
        switch self {
        case .stop, .restoreCheckpoint, .drop, .deleteSecret:
            true
        case .setUpComputer, .setUpComputerWithCopyIn, .importFiles, .start, .pause, .resume, .setNetworkMode, .allowHost, .revokeHost, .readHost, .unreadHost,
             .addSecret, .attachSecret,
             .detachSecret, .createCheckpoint, .fork, .approveLink, .denyLink, .openPort, .closePort, .grantPorts, .revokePorts, .setAskUnlisted, .answerAsk, .dismissAsk,
             .installExtension, .enableExtension, .disableExtension, .removeExtension,
             .grantService, .revokeService, .addServiceRule, .removeServiceRule:
            false
        }
    }

    /// What a destructive action ends or erases, said before the person confirms it: nil for
    /// one that is not destructive.
    public var consequence: String? {
        switch self {
        case .stop: "Programs running in it end, and work held only in memory is lost."
        case .restoreCheckpoint: "Programs running in it end, and its disk goes back to the checkpoint."
        case .drop, .deleteSecret: "This cannot be undone."
        case .setUpComputer, .setUpComputerWithCopyIn, .importFiles, .start, .pause, .resume, .setNetworkMode, .allowHost, .revokeHost, .readHost, .unreadHost,
             .addSecret, .attachSecret,
             .detachSecret, .createCheckpoint, .fork, .approveLink, .denyLink, .openPort, .closePort, .grantPorts, .revokePorts, .setAskUnlisted, .answerAsk, .dismissAsk,
             .installExtension, .enableExtension, .disableExtension, .removeExtension,
             .grantService, .revokeService, .addServiceRule, .removeServiceRule:
            nil
        }
    }

    /// The action in a few words, as a person asks for it.
    public var title: String {
        switch self {
        case .setUpComputer: "Set up computer"
        case .setUpComputerWithCopyIn: "Set up and copy in"
        case .importFiles: "Import"
        case .start: "Start"
        case .stop: "Stop"
        case .pause: "Pause"
        case .resume: "Resume"
        case .drop: "Drop"
        case .setNetworkMode: "Change network mode"
        case .allowHost: "Allow host"
        case .revokeHost: "Revoke host"
        case .readHost: "Turn reading on"
        case .unreadHost: "Turn reading off"
        case .addSecret: "Add secret"
        case .attachSecret: "Attach secret"
        case .detachSecret: "Detach secret"
        case .deleteSecret: "Delete secret"
        case .createCheckpoint: "Take checkpoint"
        case .restoreCheckpoint: "Restore checkpoint"
        case .fork: "Fork"
        case .approveLink: "Open link in browser"
        case .denyLink: "Deny link"
        case .openPort: "Open port"
        case .closePort: "Close port"
        case .grantPorts: "Pre-grant"
        case .revokePorts: "Remove pre-grant"
        case .setAskUnlisted: "Ask on unlisted hosts"
        case .answerAsk: "Answer ask"
        case .dismissAsk: "Set aside"
        case .installExtension: "Install"
        case .enableExtension: "Enable"
        case .disableExtension: "Disable"
        case .removeExtension: "Remove"
        case .grantService: "Grant service"
        case .revokeService: "Revoke service"
        case .addServiceRule: "Add service rule"
        case .removeServiceRule: "Remove rule"
        }
    }

    /// The action while it is under way.
    public var progressText: String {
        switch self {
        case .setUpComputer: "Setting up computer"
        case .setUpComputerWithCopyIn: "Setting up and copying in"
        case .importFiles: "Copying from your Mac"
        case .start: "Starting"
        case .stop: "Stopping"
        case .pause: "Pausing"
        case .resume: "Resuming"
        case .drop: "Dropping"
        case .setNetworkMode: "Changing network mode"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .readHost: "Turning reading on"
        case .unreadHost: "Turning reading off"
        case .addSecret: "Adding secret"
        case .attachSecret: "Attaching secret"
        case .detachSecret: "Detaching secret"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Taking checkpoint"
        case .restoreCheckpoint: "Restoring checkpoint"
        case .fork: "Forking"
        case .approveLink: "Opening link in browser"
        case .denyLink: "Denying link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        case .grantPorts: "Pre-granting"
        case .revokePorts: "Removing pre-grant"
        case .setAskUnlisted: "Changing asking on unlisted hosts"
        case .answerAsk: "Answering"
        case .dismissAsk: "Setting aside"
        case .installExtension: "Installing"
        case .enableExtension: "Enabling"
        case .disableExtension: "Disabling"
        case .removeExtension: "Removing"
        case .grantService: "Granting service"
        case .revokeService: "Revoking service"
        case .addServiceRule: "Adding service rule"
        case .removeServiceRule: "Removing rule"
        }
    }
}
