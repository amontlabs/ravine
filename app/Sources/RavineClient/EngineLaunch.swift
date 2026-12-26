internal import CRavineClient
import Foundation

// How the app finds the engine it starts beside itself, and starts it (`engine/src/appcore/launch.zig`). None
// of it needs a started library.

/// Where the engine keeps its data, as `ravine-engine` finds it without `--data`.
public enum RavinePaths {
    /// `$RAVINE_DATA` when it is set and not empty. Otherwise `Library/Application Support/Ravine`
    /// under `$HOME`, as `ravine-engine` finds it; an app opened from the Finder may have no
    /// `$HOME`, and then the user's home folder (`NSHomeDirectory()`) stands in for it.
    public static func defaultDataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let data = environment["RAVINE_DATA"], !data.isEmpty { return data }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent("Library/Application Support/Ravine")
    }
}

/// What starts the engine.
public struct EngineLaunchPlan: Sendable, Equatable, Codable {
    public let executable: String
    public let arguments: [String]
    /// Whether that engine can run computers.
    public let usesHelper: Bool
    /// The file its errors go to; nil for nowhere.
    public let logPath: String?

    public init(executable: String, arguments: [String], usesHelper: Bool, logPath: String? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.usesHelper = usesHelper
        self.logPath = logPath
    }
}

/// The plan for an engine on `dataDirectory`; nil when none is to be started, or none is there.
/// `executableDirectory`: the folder of the app's own program.
public func planEngineLaunch(
    dataDirectory: String, executableDirectory: String?, environment: [String: String], keychainInMemory: Bool, logPath: String?
) throws(RavineError) -> EngineLaunchPlan? {
    struct Answer: Decodable { let plan: EngineLaunchPlan? }
    let config = JSONValue.object([
        "data_dir": .string(dataDirectory), "executable_dir": executableDirectory.map(JSONValue.string) ?? .null,
        "environment": .object(environment.mapValues(JSONValue.string)), "keychain_in_memory": .bool(keychainInMemory),
        "log_path": logPath.map(JSONValue.string) ?? .null,
    ])
    var out = emptyBuf
    let status = withRavineStr(config.json()) { ravine_launcher_resolve($0, &out) }
    return try decodeLooseJSON(Answer.self, status: status, out: &out, failureMessage: "unreadable plan of an engine").plan
}

/// Starts the engine of `plan` in a session of its own and gives its process, which is this one's to wait for.
public func spawnEngine(_ plan: EngineLaunchPlan, environment: [String: String]) throws(RavineError) -> pid_t {
    let command = JSONValue.object(["executable": .string(plan.executable), "arguments": .array(plan.arguments.map(JSONValue.string))])
    var pid: pid_t = 0
    try checkStatus(withRavineStr(command.json()) { command in
        withRavineStr(plan.logPath ?? "") { log in
            withRavineStr(JSONValue.object(environment.mapValues(JSONValue.string)).json()) { ravine_launcher_spawn(command, log, $0, &pid) }
        }
    })
    return pid
}

/// Whether no engine holds the lock of `dataDirectory`, or there is no such directory.
public func isEngineLockFree(dataDirectory: String) -> Bool {
    var free = false
    do { try checkStatus(withRavineStr(dataDirectory) { ravine_launcher_lock_free($0, &free) }) } catch { return false }
    return free
}

/// What the engine says of the Linux image it gets ready, as `ravine_base_image_status` answers it. What it
/// said before `since` is not given.
public func readBaseImageStatus<Answer: Decodable>(_ type: Answer.Type, dataDirectory: String, since: Date?) throws(RavineError) -> Answer {
    let ns = since.map { RavineOptI64(present: true, value: nanoseconds($0)) } ?? RavineOptI64(present: false, value: 0)
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { ravine_base_image_status($0, ns, &out) }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable status of the Linux image")
}

/// `date` as the engine writes a time; the first or the last it can write for one before or after them all.
private func nanoseconds(_ date: Date) -> Int64 {
    let time = date.timeIntervalSince1970, seconds = time.rounded(.down)
    guard seconds > -9_223_372_036 else { return .min }
    guard seconds < 9_223_372_036 else { return .max }
    return Int64(seconds) * 1_000_000_000 + Int64((time - seconds) * 1_000_000_000)
}
