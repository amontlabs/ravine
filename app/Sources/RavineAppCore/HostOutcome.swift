import RavineClient

/// How a connection of a computer went, as its `host_reached` line says.
public enum HostOutcome: Equatable, Sendable {
    case reached
    /// Ravine kept the computer from the host.
    case refused
    /// Nobody refused it: the host did not answer, its name is nowhere, or the program left first. `why`
    /// is the boundary's word for it.
    case failed(why: String)

    /// The boundary ends a connection in one way, `refused`, and says why: these are no refusal
    /// (`engine/src/helper/boundary/relay.zig`).
    private static let failures: Set<String> = [
        "host-out-of-reach", "no-default-route", "default-route-is-a-tunnel", "name-not-found", "closed-before-hello", "no-hello-in-time",
        "program-left",
    ]

    init(_ line: RecordLine) {
        guard line.fields["denied"]?.boolValue == true else { self = .reached; return }
        if let why = line.fields["why"]?.stringValue, Self.failures.contains(why) { self = .failed(why: why) } else { self = .refused }
    }
}

extension RecordLine {
    /// How the connection of a `host_reached` line went.
    public var hostOutcome: HostOutcome { HostOutcome(self) }
}
