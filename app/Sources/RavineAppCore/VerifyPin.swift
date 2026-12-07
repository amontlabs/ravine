public struct VerifyPin: Equatable, Sendable {
    public let seq: UInt64?
    public let message: String
    public let checkedLines: UInt64?

    public init(seq: UInt64?, message: String, checkedLines: UInt64?) {
        self.seq = seq
        self.message = message
        self.checkedLines = checkedLines
    }
}
