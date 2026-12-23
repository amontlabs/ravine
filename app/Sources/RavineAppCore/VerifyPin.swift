public struct VerifyPin: Equatable, Sendable {
    public let seq: UInt64?
    public let message: String
    public let checkedLines: UInt64?
    /// The check did not run to an answer, so nothing is known against the record.
    public let couldNotCheck: Bool

    public init(seq: UInt64?, message: String, checkedLines: UInt64?, couldNotCheck: Bool = false) {
        self.seq = seq
        self.message = message
        self.checkedLines = checkedLines
        self.couldNotCheck = couldNotCheck
    }
}
