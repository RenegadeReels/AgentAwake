import Foundation
import AppKit
import IOKit
import IOKit.pwr_mgt

/// One running process, as seen at a single moment.
struct ProcessSample {
    var pid: pid_t
    var parent: pid_t
    var path: String
    /// True for anything running in a terminal window, tmux or an SSH session.
    var hasTerminal: Bool
    /// CPU time used so far, including children that have already exited.
    var cpuSeconds: Double

    var name: String { (path as NSString).lastPathComponent }
}

/// Decides whether agents (or other terminal jobs) are working, by comparing how
/// much CPU time they used between two samples.
struct ActivityDetector {
    /// Share of one CPU core a process must average between samples to count as busy.
    static let busyThreshold = 0.05

    static let agentExecutables: Set<String> = [
        "claude", "codex", "cursor", "cursor-agent", "aider", "gemini", "goose",
        "opencode", "windsurf", "ollama", "llama-server", "llama-cli", "lms",
    ]
    static let agentApps: Set<String> = [
        "claude.app", "codex.app", "cursor.app", "windsurf.app", "goose.app",
        "ollama.app", "lm studio.app",
    ]
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "tcsh", "csh", "ksh", "nu"]

    private var previous: [pid_t: ProcessSample] = [:]
    private var previousTime: TimeInterval?

    /// Returns a description of what is busy, or nil if everything is quiet.
    /// The first call only records a baseline.
    mutating func findBusyProcess(in samples: [ProcessSample], at time: TimeInterval) -> String? {
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        defer {
            previous = byPID
            previousTime = time
        }

        if let caffeinate = samples.first(where: { Self.isUserCaffeinate($0, in: byPID) }) {
            return "caffeinate (\(caffeinate.pid))"
        }

        guard let previousTime, time > previousTime else { return nil }
        for sample in samples where Self.isWatched(sample, in: byPID) {
            var before = 0.0
            // A lower total means the process ID was reused by a new process.
            if let old = previous[sample.pid], old.cpuSeconds <= sample.cpuSeconds {
                before = old.cpuSeconds
            }
            let share = (sample.cpuSeconds - before) / (time - previousTime)
            if share >= Self.busyThreshold {
                return "\(sample.name) (\(sample.pid)) at \(Int(share * 100))% CPU"
            }
        }
        return nil
    }

    /// Terminal jobs, known agents, and anything those agents started.
    static func isWatched(_ sample: ProcessSample, in byPID: [pid_t: ProcessSample]) -> Bool {
        if sample.hasTerminal { return true }
        var current: ProcessSample? = sample
        var visited: Set<pid_t> = []
        while let process = current, visited.insert(process.pid).inserted {
            if isAgent(path: process.path) { return true }
            current = byPID[process.parent]
        }
        return false
    }

    static func isAgent(path: String) -> Bool {
        let lowered = path.lowercased()
        let parts = lowered.split(separator: "/").map(String.init)
        guard let name = parts.last else { return false }
        return agentExecutables.contains(name)
            || parts.contains(where: agentApps.contains)
            // Claude Code's installer names the executable after its version number.
            || lowered.contains("/claude/versions/")
    }

    /// Someone running `caffeinate` from a shell is asking the Mac to stay awake.
    /// Claude Code also starts `caffeinate` directly, and can leave it running
    /// while it's idle, so that kind says nothing about whether work is happening.
    static func isUserCaffeinate(_ sample: ProcessSample, in byPID: [pid_t: ProcessSample]) -> Bool {
        guard sample.name == "caffeinate", let parent = byPID[sample.parent] else { return false }
        return shells.contains(parent.name)
    }
}

/// Tracks how long a locked Mac has been quiet.
struct QuietTimer {
    static let quietPeriod: TimeInterval = 15 * 60
    /// Once quiet, work has to show up in this many checks in a row to count again,
    /// so a brief background wake doesn't keep the Mac up for another quiet period.
    static let checksToResume = 2

    private(set) var isQuiet = false
    private var lastBusy: TimeInterval
    private var busyChecks = 0

    init(now: TimeInterval) {
        lastBusy = now
    }

    mutating func record(busy: Bool, at now: TimeInterval) {
        busyChecks = busy ? busyChecks + 1 : 0
        if isQuiet {
            if busyChecks >= Self.checksToResume {
                isQuiet = false
                lastBusy = now
            }
        } else if busy {
            lastBusy = now
        } else if now - lastBusy >= Self.quietPeriod {
            isQuiet = true
        }
    }
}

/// Reads live process, lock-screen and input state from macOS.
enum SystemState {
    /// Every process this user is allowed to inspect.
    static func processes() -> [ProcessSample] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap(process)
    }

    static func process(_ pid: pid_t) -> ProcessSample? {
        guard pid > 0, pid != getpid() else { return nil }

        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }

        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0 else { return nil }
        let ticks = usage.ri_user_time + usage.ri_system_time
            + usage.ri_child_user_time + usage.ri_child_system_time

        var path = [CChar](repeating: 0, count: 4096)
        proc_pidpath(pid, &path, UInt32(path.count))

        return ProcessSample(
            pid: pid,
            parent: pid_t(info.pbi_ppid),
            path: String(cString: path),
            hasTerminal: info.e_tdev != 0 && info.e_tdev != UInt32.max,
            cpuSeconds: Double(ticks) * secondsPerTick
        )
    }

    /// Process CPU times are in Mach ticks, which aren't nanoseconds on Apple silicon.
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()

    /// nil if macOS won't say, for example with no login session.
    static func isScreenLocked() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    static func secondsSinceLastInput() -> TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else { return .infinity }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// The name of another app that is asking macOS not to sleep, such as a backup
    /// or music player. Ignores the `caffeinate` that Claude Code starts by itself.
    static func otherAppPreventingSleep() -> String? {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let byProcess = unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        else { return nil }

        let types: Set<String> = [
            "PreventUserIdleSystemSleep", "PreventUserIdleDisplaySleep", "PreventSystemSleep",
            "NoIdleSleepAssertion", "NoDisplaySleepAssertion",
        ]
        let samples = Dictionary(processes().map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        for (number, assertions) in byProcess {
            let pid = number.int32Value
            guard pid != getpid(), assertions.contains(where: { assertion in
                types.contains(assertion["AssertType"] as? String ?? "")
                    && (assertion["AssertLevel"] as? Int ?? 0) != 0
            }) else { continue }

            var path = [CChar](repeating: 0, count: 4096)
            proc_pidpath(pid, &path, UInt32(path.count))
            let name = (String(cString: path) as NSString).lastPathComponent
            // powerd holds one of these whenever the display is on.
            if name == "powerd" { continue }
            if name == "caffeinate" {
                guard let sample = samples[pid],
                      ActivityDetector.isUserCaffeinate(sample, in: samples) else { continue }
            }
            return name
        }
        return nil
    }
}
