import Foundation
import Testing

@testable import RavineClient

// Files imported from your Mac in protocol v7: the spec the app sends, the `files_imported`
// event it reads back, and the six failures an import can end with.

@Suite struct ImportWireTests {
    /// `Fixtures/import_events.json` holds what `ravine-e2e-engine` handed out for a setup with a
    /// copy-in and one import more (`WireFixtureTests.importAnswersHaveTheFieldsOfTheFixtures`).
    @Test func theEnginesImportEventsDecode() throws {
        let events = try FollowResult.decodeEvents(fixture("import_events.json"))
        let started = events.compactMap { if case .operationStarted(let s) = $0.event { s } else { nil } }
        #expect(started.map(\.kind) == [.importFiles, .importFiles])
        #expect(started.allSatisfy { $0.holdsComputer && $0.computer == 1 })
        let ends = events.compactMap { if case .filesImported(let e) = $0.event { e } else { nil } }
        #expect(ends.count == 2)
        #expect(ends[0] == FilesImported(
            computer: 1, op: started[0].op,
            spec: ImportSpec(source: "/Users/fixture/code/shop-api", dest: "shop-api", includeEnv: true),
            outcome: .done,
            summary: ImportSummary(
                files: 42, dirs: 7, links: 1, bytes: 123_456, skippedIgnored: 3, skippedEnv: 1, skippedLinksOutside: 1,
                repositories: 1, sshRemotes: 1)))
        #expect(ends[1].spec == ImportSpec(source: "/Users/fixture/notes/review.md", dest: "notes/review.md", httpsRemotes: true))
        #expect(ends[1].op == started[1].op)
    }

    /// A failed import carries its summary when its walk ran, and none when it did not; one that
    /// gave up is `outcome_unknown`.
    @Test func everyEndOfAnImportDecodes() throws {
        func event(_ outcome: String, _ summary: String) -> String {
            #"{"kind":"files_imported","data":{"computer":3,"op":12,"spec":{"source":"/Users/ana/app","dest":"app","include_ignored":true,"include_env":false,"https_remotes":true},"outcome":\#(outcome),"summary":\#(summary)}}"#
        }
        let summary = #"{"files":1,"dirs":0,"links":0,"bytes":5,"skipped_ignored":0,"skipped_env":0,"skipped_links_outside":0,"skipped_special":2,"skipped_unreadable":1,"repositories":2,"ssh_remotes":0,"remotes_rewritten":0,"credentials_removed":3,"attempts":2}"#
        let spec = ImportSpec(source: "/Users/ana/app", dest: "app", includeIgnored: true, httpsRemotes: true)
        let cases: [(String, String, OperationOutcome, ImportSummary?)] = [
            (#"{"kind":"failed","data":"source_changed"}"#, summary, .failed(.sourceChanged),
             ImportSummary(files: 1, dirs: 0, links: 0, bytes: 5, skippedSpecial: 2, skippedUnreadable: 1, repositories: 2, credentialsRemoved: 3, attempts: 2)),
            (#"{"kind":"failed","data":"source_unreadable"}"#, "null", .failed(.sourceUnreadable), nil),
            (#"{"kind":"failed","data":"import_too_large"}"#, "null", .failed(.importTooLarge), nil),
            (#"{"kind":"failed","data":"guest_disk_full"}"#, "null", .failed(.guestDiskFull), nil),
            (#"{"kind":"failed","data":"nothing_to_import"}"#, "null", .failed(.nothingToImport), nil),
            (#"{"kind":"failed","data":"destination_exists"}"#, "null", .failed(.destinationExists), nil),
            (#"{"kind":"failed","data":"outcome_unknown"}"#, summary, .failed(.outcomeUnknown),
             ImportSummary(files: 1, dirs: 0, links: 0, bytes: 5, skippedSpecial: 2, skippedUnreadable: 1, repositories: 2, credentialsRemoved: 3, attempts: 2)),
        ]
        for (outcome, s, want, wantSummary) in cases {
            let decoded = try RavineJSON.decoder().decode(RavineEvent.self, from: json(event(outcome, s)))
            #expect(decoded == .filesImported(FilesImported(computer: 3, op: 12, spec: spec, outcome: want, summary: wantSummary)), "\(outcome)")
        }
        // A failure no build names is refused, not read as another.
        #expect(throws: (any Error).self) {
            try RavineJSON.decoder().decode(RavineEvent.self, from: json(event(#"{"kind":"failed","data":"source_moved"}"#, "null")))
        }
        // A spec missing a switch is refused: the engine always writes all three.
        let missing = #"{"kind":"files_imported","data":{"computer":3,"op":12,"spec":{"source":"/a","dest":"a","include_env":false,"https_remotes":true},"outcome":{"kind":"done"},"summary":null}}"#
        #expect(throws: (any Error).self) { try RavineJSON.decoder().decode(RavineEvent.self, from: json(missing)) }
    }

    /// The library names, beside the events, the imports that copied a folder Git ignores; a list
    /// that names none, or that an older library does not write, leaves the lines as they are.
    @Test func anImportOfAFolderGitIgnoresSaysSo() throws {
        func line(_ op: Int) -> String {
            #"{"seq":\#(op),"ends_input":true,"event":{"kind":"files_imported","data":{"computer":3,"op":\#(op),"spec":{"source":"/a/build","dest":"build","include_ignored":false,"include_env":false,"https_remotes":false},"outcome":{"kind":"done"},"summary":null}}}"#
        }
        func ignored(_ more: String) throws -> [Bool] {
            try FollowResult.decodeEvents(json(#"{"v":10,"events":[\#(line(4)),\#(line(5))]\#(more)}"#)).map {
                guard case .filesImported(let e) = $0.event else { return false }
                return e.ignoredFolder
            }
        }
        #expect(try ignored("") == [false, false])
        #expect(try ignored(#","ignored_folders_copied":[5]"#) == [false, true])
        func words(_ more: String) throws -> [String?] {
            try FollowResult.decodeEvents(json(#"{"v":10,"events":[\#(line(4)),\#(line(5))]\#(more)}"#)).map {
                guard case .filesImported(let e) = $0.event else { return nil }
                return e.words
            }
        }
        #expect(try words("") == [nil, nil])
        #expect(try words(#","import_notes":[{"op":4,"words":"/a/.gitignore says what Git ignores here."}]"#) == ["/a/.gitignore says what Git ignores here.", nil])
    }

    @Test func theImportOperationKindDecodes() throws {
        let row = try RavineJSON.decode(OperationRow.self, from: json(#"{"v":10,"id":4,"computer":2,"kind":"import_files"}"#))
        #expect(row.kind == .importFiles)
    }

    /// The six failures of an import have the numbers and names of `ravine_client.h`, and each
    /// says in plain words what happened and what to do.
    @Test func theImportFailuresAreNamed() {
        let named: [(RavineErrorCode, Int32, String)] = [
            (.sourceUnreadable, 46, "source_unreadable"), (.destinationExists, 47, "destination_exists"),
            (.importTooLarge, 48, "import_too_large"), (.sourceChanged, 49, "source_changed"),
            (.guestDiskFull, 50, "guest_disk_full"), (.nothingToImport, 51, "nothing_to_import"),
        ]
        for (code, raw, name) in named {
            #expect(RavineErrorCode(rawCode: raw) == code)
            #expect(RavineErrorCode(engineName: name) == code)
            #expect(code.isEngineCode)
            #expect(!code.userMessage.contains("_"))
        }
        #expect(RavineErrorCode.destinationExists.userMessage.contains("Nothing was replaced"))
        #expect(RavineErrorCode.nothingToImport.userMessage.contains("Env files"))
    }

    /// What the app hands the library: both paths whole, and each switch as it was set.
    @Test func theSpecIsHandedToTheLibraryAsSet() {
        let spec = ImportSpec(source: "/Users/ana/code/shop-api", dest: "work/shop-api", includeIgnored: true, includeEnv: false, httpsRemotes: true)
        withImportSpec(spec) { c in
            let s = c.pointee
            #expect(String(decoding: UnsafeRawBufferPointer(start: s.source.ptr, count: s.source.len), as: UTF8.self) == spec.source)
            #expect(String(decoding: UnsafeRawBufferPointer(start: s.dest.ptr, count: s.dest.len), as: UTF8.self) == spec.dest)
            #expect(s.include_ignored && !s.include_env && s.https_remotes)
        }
        // An empty destination is handed out as empty, with a pointer, never `{NULL, 0}`.
        withImportSpec(ImportSpec(source: "/a", dest: "")) { c in
            #expect(c.pointee.dest.len == 0 && c.pointee.dest.ptr != nil)
        }
    }

    /// The engine's rule for a destination (`api.GuestPath`), checked before anything is sent.
    @Test func aDestinationIsCheckedAsTheEngineChecksIt() {
        for good in ["app", "work/app", ".config/tool", "a.b", "notes/review.md", String(repeating: "a", count: 255)] {
            #expect(ImportSpec.destProblem(good) == nil, "\(good)")
        }
        let bad: [(String, ImportSpec.DestProblem)] = [
            ("", .empty), ("/etc", .absolute), ("a//b", .badName), ("a/", .badName), ("./a", .badName),
            ("a/../b", .badName), ("-rf", .badName), ("a/-b", .badName), ("a\u{7}b", .badName),
            (".ravine", .reserved), (".ravine/stage", .reserved), (String(repeating: "a", count: 256), .tooLong),
        ]
        for (dest, want) in bad { #expect(ImportSpec.destProblem(dest) == want, "\(dest)") }
        // Under `.ravine` only at the top: a folder of that name deeper is the person's own.
        #expect(ImportSpec.destProblem("work/.ravine") == nil)
        #expect(ImportSpec.defaultDest(for: "/Users/ana/code/shop-api") == "shop-api")
        #expect(ImportSpec.defaultDest(for: "/Users/ana/notes.md") == "notes.md")
    }
}
