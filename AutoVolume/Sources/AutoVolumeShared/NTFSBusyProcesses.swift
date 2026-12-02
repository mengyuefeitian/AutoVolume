import Foundation

/// A process that keeps an NTFS volume busy, as reported by `lsof`.
public struct NTFSBusyProcess: Codable, Equatable, Sendable {
    public var pid: Int32
    public var name: String

    public init(pid: Int32, name: String) {
        self.pid = pid
        self.name = name
    }
}

public enum NTFSBusyProcesses {
    private static let lsofCommandWidth = 9
    private static let hiddenExactNames: Set<String> = {
        let names = ["mds", "mds_stores", "fseventsd", "Spotlight"]
        // lsof truncates command names to 9 characters unless run with `+c 0`.
        return Set(names + names.filter { $0.count > lsofCommandWidth }.map { String($0.prefix(lsofCommandWidth)) })
    }()
    private static let hiddenNamePrefix = "mdworker"
    private static let unknownName = "?"

    /// Parses `lsof -F pc` output. Callers must run `lsof +c 0 -F pc <mountpoint>` so
    /// command names are not truncated to 9 characters. Only `p<pid>` and `c<command>` lines are read.
    /// Duplicate pids keep their first occurrence; a process without a `c` line is
    /// kept with an empty name so it still counts as a blocker.
    public static func parseLsofFields(_ output: String) -> [NTFSBusyProcess] {
        var processes: [NTFSBusyProcess] = []
        var indexByPid: [Int32: Int] = [:]
        var currentIndex: Int?
        var currentNameIsSet = false

        for line in output.split(whereSeparator: \.isNewline) {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p":
                currentNameIsSet = false
                guard let pid = Int32(value), pid > 0, indexByPid[pid] == nil else {
                    currentIndex = nil
                    continue
                }
                indexByPid[pid] = processes.count
                currentIndex = processes.count
                processes.append(NTFSBusyProcess(pid: pid, name: ""))
            case "c":
                guard let index = currentIndex, !currentNameIsSet else { continue }
                processes[index].name = value
                currentNameIsSet = true
            default:
                continue
            }
        }
        return processes
    }

    /// Drops Spotlight and file-event daemons; `diskutil unmount` asks them to let go.
    public static func userVisible(_ processes: [NTFSBusyProcess]) -> [NTFSBusyProcess] {
        processes.filter { process in
            !hiddenExactNames.contains(process.name) && !process.name.hasPrefix(hiddenNamePrefix)
        }
    }

    public static func displayLines(_ processes: [NTFSBusyProcess], limit: Int = 8) -> (lines: [String], hiddenCount: Int) {
        let shown = processes.prefix(max(limit, 0))
        let lines = shown.map { "\($0.name.isEmpty ? unknownName : $0.name) (\($0.pid))" }
        return (lines, processes.count - shown.count)
    }
}
