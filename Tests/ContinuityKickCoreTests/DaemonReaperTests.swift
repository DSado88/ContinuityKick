import XCTest
@testable import ContinuityKickCore

/// Records every command and returns scripted results so we can assert on
/// exactly what the reaper tries to kill — without touching real daemons.
final class MockRunner: CommandRunning, @unchecked Sendable {
    struct Call: Equatable { let path: String; let args: [String] }
    private(set) var calls: [Call] = []
    private(set) var privilegedScripts: [String] = []

    var handler: (String, [String]) -> CommandResult = { _, _ in CommandResult(exitCode: 0) }
    var privilegedHandler: (String) -> CommandResult = { _ in CommandResult(exitCode: 0) }

    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        calls.append(Call(path: executablePath, args: arguments))
        return handler(executablePath, arguments)
    }

    func runPrivileged(shellScript: String) -> CommandResult {
        privilegedScripts.append(shellScript)
        return privilegedHandler(shellScript)
    }
}

final class DaemonReaperTests: XCTestCase {

    func testUserSpaceTargetsCorrectDaemonsAndNeverEscalates() {
        let runner = MockRunner()
        let reaper = DaemonReaper(runner: runner)
        _ = reaper.reapUserSpace()

        let killed = runner.calls.filter { $0.path == "/usr/bin/killall" }.flatMap(\.args)
        XCTAssertEqual(killed, ["avconferenced", "ContinuityCaptureAgent", "sharingd", "rapportd"])
        // Regression: dead legacy names must be gone.
        XCTAssertFalse(killed.contains("VDCAssistant"))
        XCTAssertFalse(killed.contains("AppleCameraAssistant"))
        XCTAssertFalse(killed.contains("mediacontinuityd"))
        // User-space tier must never trigger an admin prompt.
        XCTAssertTrue(runner.privilegedScripts.isEmpty)
    }

    func testSkipSparesNamedDaemonAndStillKillsOthers() {
        let runner = MockRunner()
        let reaper = DaemonReaper(runner: runner)
        let results = reaper.reapUserSpace(skip: ["avconferenced": "call active"])

        // avconferenced must NOT be killed…
        let killed = runner.calls.filter { $0.path == "/usr/bin/killall" }.flatMap(\.args)
        XCTAssertFalse(killed.contains("avconferenced"))
        // …but the other three still are.
        XCTAssertEqual(killed, ["ContinuityCaptureAgent", "sharingd", "rapportd"])

        let avc = results.first { $0.name == "avconferenced" }
        XCTAssertEqual(avc?.status, .skipped("call active"))

        let summary = ReapSummary.describe(results)
        XCTAssertTrue(summary.contains("skipped avconferenced"), "summary was: \(summary)")
    }

    func testClassifyKillall() {
        XCTAssertEqual(DaemonReaper.classifyKillall(CommandResult(exitCode: 0)), .killed)
        XCTAssertEqual(DaemonReaper.classifyKillall(CommandResult(exitCode: 1, stderr: "No matching processes belonging to you were found")),
                       .notRunning)
        XCTAssertEqual(DaemonReaper.classifyKillall(CommandResult(exitCode: 1, stderr: "Operation not permitted")),
                       .permissionDenied)
        if case .error = DaemonReaper.classifyKillall(CommandResult(exitCode: 2, stderr: "weird")) {} else {
            XCTFail("expected error")
        }
    }

    func testCameraHWDaemonDetection() {
        XCTAssertTrue(DaemonReaper.isCameraHWDaemon("cameracaptured"))
        XCTAssertTrue(DaemonReaper.isCameraHWDaemon("appleh16camerad"))
        XCTAssertTrue(DaemonReaper.isCameraHWDaemon("appleh13camerad"))
        XCTAssertFalse(DaemonReaper.isCameraHWDaemon("applehcamerad"))   // no digits
        XCTAssertFalse(DaemonReaper.isCameraHWDaemon("ContinuityCaptureAgent"))
        XCTAssertFalse(DaemonReaper.isCameraHWDaemon("avconferenced"))
    }

    func testParsePSOutput() {
        let ps = """
        /usr/libexec/ContinuityCaptureAgent
        /usr/libexec/cameracaptured
        /usr/sbin/appleh16camerad
        /usr/libexec/avconferenced
        /sbin/launchd
        """
        XCTAssertEqual(DaemonReaper.parseCameraHWDaemons(fromPSOutput: ps),
                       ["cameracaptured", "appleh16camerad"])
    }

    func testPrivilegedSweepBuildsScriptFromDiscoveredDaemons() {
        let runner = MockRunner()
        runner.handler = { path, args in
            if path == "/bin/ps" {
                return CommandResult(exitCode: 0, stdout: "/usr/libexec/cameracaptured\n/usr/sbin/appleh16camerad\n")
            }
            return CommandResult(exitCode: 0)
        }
        let reaper = DaemonReaper(runner: runner)
        let result = reaper.reapPrivileged()

        XCTAssertEqual(result.status, .ran)
        XCTAssertEqual(runner.privilegedScripts.count, 1)
        let script = runner.privilegedScripts[0]
        XCTAssertTrue(script.contains("killall cameracaptured appleh16camerad"))
        XCTAssertTrue(script.contains("pkill -HUP bluetoothd"))
        XCTAssertTrue(script.contains("; true"))
        XCTAssertTrue(result.targeted.contains("bluetoothd"))
    }

    func testPrivilegedSweepDetectsCancellation() {
        let runner = MockRunner()
        runner.privilegedHandler = { _ in CommandResult(exitCode: 1, stderr: "User canceled. (-128)") }
        let reaper = DaemonReaper(runner: runner)
        XCTAssertEqual(reaper.reapPrivileged().status, .cancelled)
    }

    func testPrivilegedSweepFallsBackWhenDiscoveryEmpty() {
        let runner = MockRunner()
        runner.handler = { path, _ in
            // ps returns nothing useful
            return path == "/bin/ps" ? CommandResult(exitCode: 0, stdout: "/sbin/launchd\n") : CommandResult(exitCode: 0)
        }
        let reaper = DaemonReaper(runner: runner)
        let result = reaper.reapPrivileged()
        XCTAssertEqual(result.status, .ran)
        XCTAssertTrue(runner.privilegedScripts[0].contains("cameracaptured"))
    }
}
