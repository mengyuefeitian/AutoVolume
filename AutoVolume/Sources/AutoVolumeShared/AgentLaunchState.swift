import Foundation

/// Reads `launchctl print gui/<uid>/<label>` output. A job can stay loaded after it dies (it has no
/// KeepAlive), so "launchctl print succeeds" says nothing about whether the Agent is alive.
public enum AgentLaunchState {
    public static func isRunning(launchctlPrint output: String) -> Bool {
        output.split(separator: "\n").contains { line in
            line.trimmingCharacters(in: .whitespaces) == "state = running"
        }
    }
}
