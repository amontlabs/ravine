import RavineClient

/// The short word the record shows in front of a line, in its tag column.
public enum RecordLineTag {
    /// "Gap" is the recorder's own word that lines are missing: a report that names the kind
    /// `gap` is tagged as the report it is.
    public static func of(_ line: RecordLine) -> String {
        switch line.kind {
        case .event: "Engine"
        case .modelCall: "Model"
        case .toolCall: "Tool"
        case .fileChange: "File"
        case .hostReached: "Host"
        case .control: "Control"
        case .gap, .diskGap, .silence:
            switch EpistemicClassifier.classify(recordLine: line) {
            case .gap: "Gap"
            case .fact: "Control"
            default: "Report"
            }
        case .report: "Report"
        case .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
             .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
             .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
             .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected: line.kind.rawValue
        case .other(let name): line.kind == EpistemicClassifier.agentSummaryOfOldRecords ? "Report" : name
        }
    }
}
