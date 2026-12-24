internal import CRavineClient
import Foundation

/// Reads the list of servers of `dataDirectory`, which `ravine` keeps too, as `ravine_hosts_read`
/// answers it (`engine/src/io/hosts.zig`). Needs no started library.
public func readHostsFile<Answer: Decodable>(_ type: Answer.Type, dataDirectory: String) throws(RavineError) -> Answer {
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { ravine_hosts_read($0, &out) }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable list of servers")
}

/// Carries out `change`, JSON in the form `ravine_hosts_change` takes, on the same list. It waits for
/// `ravine` to be done with the list.
public func changeHostsFile<Answer: Decodable>(
    _ type: Answer.Type, dataDirectory: String, change: Data
) throws(RavineError) -> Answer {
    var out = emptyBuf
    let status = withRavineStr(dataDirectory) { d in
        withRavineStr(String(decoding: change, as: UTF8.self)) { ravine_hosts_change(d, $0, &out) }
    }
    return try decodeLooseJSON(type, status: status, out: &out, failureMessage: "unreadable answer to a change of the servers")
}
