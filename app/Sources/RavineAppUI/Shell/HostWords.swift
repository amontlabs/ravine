import Foundation
import RavineAppCore
import RavineClient

extension HostReachability {
    var connectionMark: EngineConnection {
        switch self {
        case .live: .connected
        case .connecting, .updating, .updateMacApp, .noSharedProtocol, .otherEngine: .connecting
        case .offline, .updateFailed: .disconnected
        }
    }
}

extension FleetComputerRow {
    /// What VoiceOver reads for its row in the sidebar, whose own label takes the place of the
    /// mark's words.
    var spokenLabel: String {
        let state = state.workbenchWord(pauseCause)
        return actionsEnabled ? "\(qualifiedName), \(state)" : "\(qualifiedName), \(state), server offline"
    }
}
