import XCTest
@testable import AgentAwake

final class ActivityMonitorTests: XCTestCase {
    private func sample(
        _ pid: pid_t, _ path: String, parent: pid_t = 1, terminal: Bool = false, cpu: Double = 0
    ) -> ProcessSample {
        ProcessSample(pid: pid, parent: parent, path: path, hasTerminal: terminal, cpuSeconds: cpu)
    }

    private func busy(_ before: [ProcessSample], _ after: [ProcessSample]) -> String? {
        var detector = ActivityDetector()
        _ = detector.findBusyProcess(in: before, at: 100)
        return detector.findBusyProcess(in: after, at: 130)
    }

    // MARK: ActivityDetector

    func testFirstCheckIsOnlyABaseline() {
        var detector = ActivityDetector()
        XCTAssertNil(detector.findBusyProcess(in: [sample(10, "/bin/make", terminal: true, cpu: 500)], at: 100))
    }

    func testTerminalJobCountsOnlyWhenUsingCPU() {
        let before = [sample(10, "/usr/bin/make", terminal: true, cpu: 500)]
        XCTAssertNil(busy(before, [sample(10, "/usr/bin/make", terminal: true, cpu: 501)]))
        XCTAssertNotNil(busy(before, [sample(10, "/usr/bin/make", terminal: true, cpu: 503)]))
    }

    func testUnrelatedAppIsIgnored() {
        let path = "/Applications/Safari.app/Contents/MacOS/Safari"
        XCTAssertNil(busy([sample(10, path)], [sample(10, path, cpu: 30)]))
    }

    func testProcessStartedByAnAgentCounts() {
        let agent = sample(10, "/Users/me/.local/share/claude/versions/2.1.0")
        let shell = sample(11, "/bin/zsh", parent: 10)
        XCTAssertNotNil(busy([agent, shell], [agent, shell, sample(12, "/usr/bin/clang", parent: 11, cpu: 10)]))
    }

    func testReusedProcessIDIsTreatedAsNew() {
        XCTAssertNotNil(busy(
            [sample(10, "/bin/a", terminal: true, cpu: 500)],
            [sample(10, "/bin/b", terminal: true, cpu: 10)]
        ))
    }

    func testAgentPaths() {
        XCTAssertTrue(ActivityDetector.isAgent(path: "/opt/homebrew/bin/codex"))
        XCTAssertTrue(ActivityDetector.isAgent(path: "/Applications/LM Studio.app/Contents/MacOS/LM Studio"))
        XCTAssertFalse(ActivityDetector.isAgent(path: "/Users/me/claude/notes/server"))
        XCTAssertFalse(ActivityDetector.isAgent(path: ""))
    }

    func testOnlyCaffeinateFromAShellCounts() {
        let fromShell = [sample(10, "/bin/zsh"), sample(11, "/usr/bin/caffeinate", parent: 10)]
        let fromAgent = [sample(10, "/opt/homebrew/bin/node"), sample(11, "/usr/bin/caffeinate", parent: 10)]
        XCTAssertNotNil(busy(fromShell, fromShell))
        XCTAssertNil(busy(fromAgent, fromAgent))
    }

    // MARK: QuietTimer

    func testGoesQuietAfterQuietPeriodAndWorkResetsIt() {
        var timer = QuietTimer(now: 0)
        timer.record(busy: false, at: 899)
        XCTAssertFalse(timer.isQuiet)
        timer.record(busy: true, at: 899)
        timer.record(busy: false, at: 1798)
        XCTAssertFalse(timer.isQuiet)
        timer.record(busy: false, at: 1799)
        XCTAssertTrue(timer.isQuiet)
    }

    func testResumesOnlyAfterSustainedWork() {
        var timer = QuietTimer(now: 0)
        timer.record(busy: false, at: 900)
        timer.record(busy: true, at: 930)
        timer.record(busy: false, at: 960)
        timer.record(busy: true, at: 990)
        XCTAssertTrue(timer.isQuiet)
        timer.record(busy: true, at: 1020)
        XCTAssertFalse(timer.isQuiet)
        timer.record(busy: false, at: 1050)
        XCTAssertFalse(timer.isQuiet)
    }

    // MARK: Real processes

    /// Runs a command in its own terminal and returns what the detector sees after 3 seconds.
    private func detectInTerminal(_ command: [String]) throws -> (isWatched: Bool, busy: String?) {
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        script.arguments = ["-q", "/dev/null"] + command
        script.standardInput = Pipe()
        script.standardOutput = FileHandle.nullDevice
        try script.run()
        defer { script.terminate() }
        Thread.sleep(forTimeInterval: 1)

        func child() throws -> ProcessSample {
            try XCTUnwrap(SystemState.processes().first { $0.parent == script.processIdentifier })
        }
        var detector = ActivityDetector()
        let first = try child()
        _ = detector.findBusyProcess(in: [first], at: ProcessInfo.processInfo.systemUptime)
        Thread.sleep(forTimeInterval: 3)
        let second = try child()
        let busy = detector.findBusyProcess(in: [second], at: ProcessInfo.processInfo.systemUptime)
        kill(second.pid, SIGKILL)
        return (second.hasTerminal, busy)
    }

    func testRealBusyTerminalJob() throws {
        let result = try detectInTerminal(["/bin/sh", "-c", "while :; do :; done"])
        XCTAssertTrue(result.isWatched)
        // A full-speed loop should read as roughly one core, which also checks the time units.
        let percent = try XCTUnwrap(result.busy?.components(separatedBy: " at ").last?.prefix { $0.isNumber })
        XCTAssertGreaterThan(try XCTUnwrap(Int(percent)), 30)
        XCTAssertLessThan(try XCTUnwrap(Int(percent)), 130)
    }

    func testRealIdleTerminalJob() throws {
        let result = try detectInTerminal(["/bin/sleep", "60"])
        XCTAssertTrue(result.isWatched)
        XCTAssertNil(result.busy)
    }

    func testReadingSleepAssertionsSeesUserCaffeinate() throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/bash")
        shell.arguments = ["-c", "/usr/bin/caffeinate -i -t 20 & wait"]
        try shell.run()
        defer { kill(shell.processIdentifier, SIGKILL) }
        Thread.sleep(forTimeInterval: 2)
        XCTAssertNotNil(SystemState.otherAppPreventingSleep())
    }
}
