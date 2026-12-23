import Dispatch
import Foundation
import RavineClient

// What the app shows of the extensions the engine holds: the presets that fill the Add Host and
// Add Secret forms, each extension's place on a computer and what it offers to do there, and the
// values of a panel the engine folded. Everything here is read from the engine's list, its
// inspection, its panels and the state shown; nothing here changes a computer.

// ---------------------------------------------------------------------------------------------
// Presets
// ---------------------------------------------------------------------------------------------

/// One extension whose presets fill the app's forms: its hosts, the hosts it reads by default and
/// its secret templates, as the engine's list gives them.
public struct ExtensionPresetOption: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let origin: ExtensionOrigin
    public let hosts: [String]
    public let read: [String]
    public let secrets: [ExtensionSecretTemplate]
}

/// The presets of every extension the engine holds, shipped ones first, then imported ones, each
/// group by name, whatever its case. An extension whose manifest is missing has no presets.
public enum ExtensionPresets {
    public static func options(_ list: ExtensionList?) -> [ExtensionPresetOption] {
        let held = (list?.extensions ?? []).compactMap { e -> ExtensionPresetOption? in
            guard e.origin != .missing, let grants = e.grants else { return nil }
            return ExtensionPresetOption(
                id: e.id, name: e.name ?? e.id, origin: e.origin, hosts: grants.hostsToAllow, read: grants.hostsToRead,
                secrets: grants.secretTemplates)
        }
        return held.sorted { ($0.origin == .shipped ? 0 : 1, $0.name.lowercased(), $0.id) < ($1.origin == .shipped ? 0 : 1, $1.name.lowercased(), $1.id) }
    }

    /// The presets that bring hosts: what the Add Host picker lists.
    public static func hostOptions(_ list: ExtensionList?) -> [ExtensionPresetOption] {
        options(list).filter { !$0.hosts.isEmpty }
    }

    /// Every secret template, with the extension it comes from: what the Add Secret picker lists.
    public static func secretOptions(_ list: ExtensionList?) -> [SecretPresetOption] {
        options(list).flatMap { option in
            option.secrets.map {
                SecretPresetOption(extensionId: option.id, extensionName: option.name, origin: option.origin, template: $0)
            }
        }
    }

    /// The variable a secret named after a template is read under, for the attach form: nil when
    /// no template has that name.
    public static func envVar(forSecretNamed name: String, in list: ExtensionList?) -> String? {
        secretOptions(list).first { $0.template.template == name }?.template.envVar
    }
}

/// A secret template of an extension, as the Add Secret picker lists it.
public struct SecretPresetOption: Equatable, Sendable, Identifiable {
    public let extensionId: String
    public let extensionName: String
    /// Where the extension comes from: one imported chose its name itself.
    public let origin: ExtensionOrigin
    public let template: ExtensionSecretTemplate

    public var id: String { "\(extensionId)/\(template.template)" }

    /// The Add Secret form filled from it. It holds no value: the person pastes the value.
    public var draft: PresetSecretDraft {
        PresetSecretDraft(
            name: template.template, envVar: template.envVar, hosts: template.hosts, readSuggested: template.hosts,
            places: template.places, knownPrefix: template.knownPrefix.isEmpty ? nil : template.knownPrefix)
    }
}

/// Hosts that carry the sign-in of a consumer subscription whose provider suspends accounts when
/// a third-party tool reads that traffic (`google-sign-in-unread`): Gemini CLI and Antigravity
/// CLI signed in with a Google account reach Google through Code Assist. A preset never reads
/// them by default, and the Add Host form warns when the person turns reading on for one.
public enum SubscriptionSignIn {
    public static let hosts: Set<String> = ["cloudcode-pa.googleapis.com"]

    public static func isSignInHost(_ host: String) -> Bool {
        hosts.contains(host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Whether turning reading on for `host` is warned of first: it carries a subscription's
    /// sign-in. The Boundary switch, the Add Host field and the preset's form all ask this.
    public static func warnsBeforeReading(_ host: String, read: Bool) -> Bool {
        read && isSignInHost(host)
    }

    /// The sign-in hosts that installing or enabling an extension would turn reading on for, as
    /// the engine's plan names them: the Extensions panel warns of each beside the change.
    public static func reads(in plan: ExtensionPlan) -> [String] {
        plan.hostsToRead.filter(isSignInHost)
    }
}

/// The Add Host form filled from a preset: each host it allows and whether its `Read traffic` box
/// is ticked. What the computer holds of each host is read from the computer as it is now, never
/// kept from when the form was filled, so a host allowed, revoked or read meanwhile counts. Nothing
/// is sent until the person adds it.
public struct HostPresetDraft: Equatable, Sendable {
    public let presetId: String
    public let presetName: String
    public private(set) var rows: [Row]

    public struct Row: Equatable, Sendable, Identifiable {
        public let host: String
        /// Whether the box is ticked: the preset reads it by default, or the computer reads it.
        public var read: Bool
        /// The preset reads it by default; never for a subscription's sign-in.
        public let readByDefault: Bool
        /// It carries a subscription's sign-in (`SubscriptionSignIn`).
        public let signIn: Bool

        public var id: String { host }

        /// Reading is on for a subscription's sign-in: the form warns.
        public var warns: Bool { signIn && read }
    }

    /// The form for `option` on `computer`: a host the preset reads starts ticked, unless it
    /// carries a subscription's sign-in; a host the computer reads already starts ticked.
    public init(option: ExtensionPresetOption, computer: ComputerRow) {
        presetId = option.id
        presetName = option.name
        let read = Set(computer.readHosts.map { $0.lowercased() })
        let presetRead = Set(option.read.map { $0.lowercased() })
        rows = option.hosts.map { host in
            let key = host.lowercased()
            let signIn = SubscriptionSignIn.isSignInHost(key)
            let byDefault = presetRead.contains(key) && !signIn
            return Row(host: key, read: read.contains(key) || byDefault, readByDefault: byDefault, signIn: signIn)
        }
    }

    /// Whether `computer` allows `host` now.
    public static func allowed(_ host: String, on computer: ComputerRow) -> Bool {
        computer.hosts.contains { $0.lowercased() == host }
    }

    /// Whether `computer` reads `host` now.
    public static func read(_ host: String, on computer: ComputerRow) -> Bool {
        computer.readHosts.contains { $0.lowercased() == host }
    }

    public mutating func setRead(_ host: String, _ on: Bool) {
        guard let i = rows.firstIndex(where: { $0.host == host }) else { return }
        rows[i].read = on
    }

    public mutating func remove(_ host: String) {
        rows.removeAll { $0.host == host }
    }

    /// Whether any row warns.
    public var warns: Bool { rows.contains(where: \.warns) }

    /// What adding the form sends to `computer` as it is now, in order: every host it does not
    /// allow yet is allowed, then reading is turned on or off where the box differs from it. A
    /// closed computer's reading is not changed from here, as its switches are off.
    public func steps(computer: ComputerRow) -> [UserAction] {
        let c = computer.id
        var steps: [UserAction] = rows.filter { !Self.allowed($0.host, on: computer) }.map { .allowHost(computer: c, host: $0.host) }
        guard computer.networkMode != .closed else { return steps }
        for row in rows where row.read != Self.read(row.host, on: computer) {
            steps.append(row.read ? .readHost(computer: c, host: row.host) : .unreadHost(computer: c, host: row.host))
        }
        return steps
    }
}

extension ExtensionPresetCatalog {
    /// The Add Secret form filled from a template the engine listed, with no value.
    public static func prefillAddSecret(from template: ExtensionSecretTemplate) -> PresetSecretDraft {
        SecretPresetOption(extensionId: "", extensionName: "", origin: .shipped, template: template).draft
    }
}

// ---------------------------------------------------------------------------------------------
// Extensions on a computer
// ---------------------------------------------------------------------------------------------

/// Where an extension stands on one computer.
public enum ExtensionStatus: String, Equatable, Sendable {
    case installed
    case disabled
    case notInstalled
}

/// What the person can do with an extension (`import-then-install`): install it the first time
/// on a computer, disable and enable it there, or remove an imported one.
public enum ExtensionLifecycle: String, Equatable, Sendable, CaseIterable {
    case install
    case enable
    case disable
    case remove
}

/// One extension as the Extensions panel lists it: what its manifest is, where it stands on the
/// computer picked, on how many computers it is installed, and what it offers to do.
public struct ExtensionCatalogRow: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let origin: ExtensionOrigin
    public let about: String?
    public let grants: ExtensionGrants?
    /// Its place on the computer picked; nil with no computer picked.
    public let status: ExtensionStatus?
    /// How many computers have it installed, and how many of them enabled.
    public let installedOn: Int
    public let enabledOn: Int
    public let offers: [ExtensionLifecycle]
}

public enum ExtensionCatalog {
    /// Every extension of the engine's list, with its place on `computer` from the state shown,
    /// which is newer than the list's own installations. Shipped first, then imported, then
    /// missing, each by name.
    public static func rows(list: ExtensionList?, projection: RavineProjection?, computer: UInt64?) -> [ExtensionCatalogRow] {
        let installed = projection?.extensions ?? []
        let rows = (list?.extensions ?? []).map { e -> ExtensionCatalogRow in
            let mine = installed.filter { $0.id == e.id }
            let here = computer.flatMap { c in mine.first { $0.computer == c } }
            let status: ExtensionStatus? = computer.map { _ in
                guard let here else { return .notInstalled }
                return here.enabled ? .installed : .disabled
            }
            return ExtensionCatalogRow(
                id: e.id, name: e.name ?? e.id, origin: e.origin, about: e.about, grants: e.grants, status: status,
                installedOn: mine.count, enabledOn: mine.filter(\.enabled).count,
                offers: offers(origin: e.origin, status: status, enabledAnywhere: mine.contains(where: \.enabled)))
        }
        func rank(_ o: ExtensionOrigin) -> Int {
            switch o {
            case .shipped: 0
            case .imported: 1
            case .missing: 2
            }
        }
        return rows.sorted { (rank($0.origin), $0.name.lowercased(), $0.id) < (rank($1.origin), $1.name.lowercased(), $1.id) }
    }

    /// What an extension offers on the computer picked: install where it is not installed, enable
    /// where it is disabled, disable where it is on; and, for one imported or missing that no
    /// computer has enabled, remove. A missing extension has no manifest to install or enable.
    public static func offers(origin: ExtensionOrigin, status: ExtensionStatus?, enabledAnywhere: Bool) -> [ExtensionLifecycle] {
        var out: [ExtensionLifecycle] = []
        switch status {
        case .notInstalled?: if origin != .missing { out.append(.install) }
        case .disabled?: if origin != .missing { out.append(.enable) }
        case .installed?: out.append(.disable)
        case nil: break
        }
        if origin != .shipped, !enabledAnywhere { out.append(.remove) }
        return out
    }

    /// How many extensions of each origin, and how many are installed on the computer picked.
    public static func counts(_ rows: [ExtensionCatalogRow]) -> (shipped: Int, imported: Int, missing: Int, installed: Int) {
        (rows.filter { $0.origin == .shipped }.count, rows.filter { $0.origin == .imported }.count,
         rows.filter { $0.origin == .missing }.count, rows.filter { $0.status == .installed || $0.status == .disabled }.count)
    }

    /// The action that does `lifecycle` with extension `id` on `computer`. Installing and
    /// enabling confirm the digest of the inspection shown, which the engine checks.
    public static func action(_ lifecycle: ExtensionLifecycle, id: String, computer: UInt64, shownDigest: String?) -> UserAction? {
        switch lifecycle {
        case .install: shownDigest.map { .installExtension(computer: computer, id: id, shownDigest: $0) }
        case .enable: shownDigest.map { .enableExtension(computer: computer, id: id, shownDigest: $0) }
        case .disable: .disableExtension(computer: computer, id: id)
        case .remove: .removeExtension(id: id)
        }
    }
}

/// What the person sees of an import: nothing yet, under way, kept, refused with the engine's
/// reason and the path to the part refused, failed, or a file that could not be read.
public enum ExtensionImportState: Equatable, Sendable {
    case idle
    case importing
    case imported(id: String, digest: String)
    case refused(ExtensionImportRefusal)
    case failed(RavineError)
    /// The file picked was not read, with why.
    case unreadable(String)
}

/// Reading a manifest file picked in the app, as `ravine extensions import <path>` reads one: never
/// more than one byte past the most the engine takes (`api.ManifestBytes`), so a huge or slow file
/// never fills memory, and never on the main actor.
public enum ManifestFile {
    /// The most bytes of a manifest the engine takes.
    public static let limit = 65_535

    public enum Problem: Error, Equatable, Sendable {
        /// Larger than the engine takes: refused as the engine refuses it, `tooLarge`.
        case tooLarge
        /// Not opened or not read, with the system's reason.
        case unreadable(String)
    }

    private static let manifestIO = DispatchQueue(label: "dev.ravine.manifest-io", qos: .userInitiated)

    /// The bytes of the file at `url`, at most `limit + 1` of them read, inside the access the
    /// file picker granted to it.
    public static func read(_ url: URL, limit: Int = ManifestFile.limit) async -> Result<Data, Problem> {
        await withCheckedContinuation { continuation in
            manifestIO.async {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let result: Result<Data, Problem>
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    var data = Data()
                    while data.count <= limit {
                        guard let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty else { break }
                        data.append(chunk)
                    }
                    result = data.count > limit ? .failure(.tooLarge) : .success(data)
                } catch {
                    result = .failure(.unreadable(error.localizedDescription))
                }
                continuation.resume(returning: result)
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Panels
// ---------------------------------------------------------------------------------------------

/// A panel of one computer: the extension that brings it and its id.
public struct PanelKey: Hashable, Sendable {
    public let computer: UInt64
    public let `extension`: String
    public let panel: String

    public init(computer: UInt64, extension: String, panel: String) {
        self.computer = computer
        self.extension = `extension`
        self.panel = panel
    }
}

/// An extension's inspection, with what installing or enabling it on `computer` would change
/// there when one is named.
public struct ExtensionInspectKey: Hashable, Sendable {
    public let id: String
    public let computer: UInt64?

    public init(id: String, computer: UInt64?) {
        self.id = id
        self.computer = computer
    }
}

public enum PanelFormat {
    /// What a cell shows: a number with thin-space thousands, a text as a row shows one a program chose, a
    /// yes or no, and a dash for null or anything else.
    public static func text(_ value: JSONValue) -> String {
        switch value {
        case .null: "—"
        case .bool(let b): b ? "yes" : "no"
        case .string(let s): s.isEmpty ? "—" : ShownText.inRow(s)
        case .int(let n): grouped(n.magnitude, negative: n < 0)
        case .uint(let n): grouped(n, negative: false)
        case .double(let d): decimal(d)
        case .array, .object: "—"
        }
    }

    /// A number that is not an integer on the wire, as `ravine panels show` writes it, short: a
    /// whole one grouped as an integer; a fraction to six significant digits without trailing
    /// zeros, so `0.0042` stays `0.0042`; one too large or too small for that as `1e+300` or
    /// `4.2e-5`, so no value is wider than a few characters. Matches `panelNum` in the workbench.
    static func decimal(_ d: Double) -> String {
        guard d.isFinite else { return "—" }
        let m = d.magnitude
        let sign = d < 0 ? "−" : ""
        if m == 0 { return "0" }
        if m < 1e15, m == m.rounded() { return grouped(UInt64(m), negative: d < 0) }
        if m >= 1e15 || m < 1e-4 {
            // `4.20e-05` → `4.2e-5`
            let parts = String(format: "%.2e", m).split(separator: "e")
            var mantissa = String(parts[0])
            while mantissa.hasSuffix("0") { mantissa.removeLast() }
            if mantissa.hasSuffix(".") { mantissa.removeLast() }
            let exponent = Int(parts[1]) ?? 0
            return "\(sign)\(mantissa)e\(exponent < 0 ? "-" : "+")\(exponent.magnitude)"
        }
        let decimals = max(0, 6 - (Int(log10(m).rounded(.down)) + 1))
        let parts = String(format: "%.\(decimals)f", m).split(separator: ".", omittingEmptySubsequences: false)
        var fraction = parts.count > 1 ? String(parts[1]) : ""
        while fraction.hasSuffix("0") { fraction.removeLast() }
        let whole = grouped(UInt64(parts[0]) ?? 0, negative: d < 0)
        return fraction.isEmpty ? whole : "\(whole).\(fraction)"
    }

    /// `1 234 567`, grouped by thin spaces.
    static func grouped(_ n: UInt64, negative: Bool) -> String {
        let digits = String(n)
        var out = ""
        for (i, c) in digits.enumerated() {
            if i > 0, (digits.count - i) % 3 == 0 { out.append("\u{2009}") }
            out.append(c)
        }
        return (negative ? "−" : "") + out
    }

    /// Whether a value is a number, so its column lines up on the right.
    public static func isNumber(_ value: JSONValue) -> Bool {
        switch value {
        case .int, .uint, .double: true
        case .null, .bool, .string, .array, .object: false
        }
    }

    /// The marks under a panel: rows the engine left out as unreadable, and calls it split in
    /// two. Empty when there are none.
    public static func notes(_ view: PanelView) -> [String] {
        var out: [String] = []
        if view.skipped > 0 { out.append("\(view.skipped) unreadable \(view.skipped == 1 ? "line" : "lines") skipped") }
        if view.callsSplit > 0 { out.append("\(view.callsSplit) \(view.callsSplit == 1 ? "call" : "calls") split") }
        return out
    }
}
