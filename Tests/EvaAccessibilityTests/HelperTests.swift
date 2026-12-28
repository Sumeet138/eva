import EvaCore
import Foundation
import Testing
@testable import EvaAccessibility

@Suite struct HelperTests {
    @Test func roundtripsHelperProtocol() throws {
        let req = HelperRequest.snapshotForeground(maxNodes: 90)
        let raw = try JSONValue(encoding: req).jsonString
        #expect(try JSONDecoder().decode(HelperRequest.self, from: Data(raw.utf8)) == req)
        #expect(raw == #"{"max_nodes":90,"op":"snapshot_foreground"}"#)

        #expect(try JSONValue(encoding: HelperResponse.pong).jsonString.containsText("\"pong\""))
    }

    // MARK: More cases

    @Test func helperAnswersPingAndReportsBadRequests() async {
        let engine = UiaEngine.start()
        #expect(await respond(to: #"{"op":"ping"}"#, engine) == .pong)
        guard case .error(let message) = await respond(to: #"{"op":"reboot"}"#, engine) else {
            Issue.record("an unknown request must be an error")
            return
        }
        #expect(message.startsWith("invalid helper request: "))
    }

    /// A shell script stands in for `eva uia-helper`.
    @Test func supervisorExchangesLinesAndSurvivesAHelperThatExits() throws {
        let exe = FileManager.default.temporaryDirectory.appending(path: "eva-helper-\(UUID().hyphenated).sh")
        defer { try? FileManager.default.removeItem(at: exe) }
        let script = """
            #!/bin/sh
            [ "$1" = uia-helper ] || exit 1
            read line; echo '{"status":"pong"}'
            read line; echo '{"status":"error","message":"no"}'
            """
        try Data(script.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)

        let helper = try SupervisedUiaHelper.spawn(exe)
        #expect(try helper.request(.ping) == .pong)
        #expect(try helper.request(.snapshotWindow(hwnd: 1, maxNodes: 5)) == .error(message: "no"))
        #expect(throws: (any Error).self) { try helper.request(.ping) }
        #expect(throws: EvaError.self) { try SupervisedUiaHelper.spawn(URL(filePath: "/nonexistent/eva")) }
    }
}
