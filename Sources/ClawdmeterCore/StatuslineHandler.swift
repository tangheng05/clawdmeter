import Foundation

public enum StatuslineHandler {
    /// Saves `rate_limits` for the app, then returns the line Claude Code should display.
    public static func handle(input: Data, paths: ClaudePaths, now: Date = .now,
                              runPrevious: (String, Data) -> String?) -> String {
        let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any]

        if let limits = json?["rate_limits"] as? [String: Any] {
            let account = Account.current(paths)
            if needsWrite(limits, account: account, paths: paths, now: now) {
                var saved: [String: Any] = ["ts": now.timeIntervalSince1970, "rate_limits": limits]
                saved["account"] = account
                if let data = try? JSONSerialization.data(withJSONObject: saved) {
                    try? writeAtomically(data, to: paths.limitsFile)
                }
            }
        }

        if let rawId = json?["session_id"] as? String, let id = sanitizedSessionId(rawId),
           let used = ((json?["context_window"] as? [String: Any])?["used_percentage"] as? NSNumber)?.doubleValue {
            recordContext(used, sessionId: id, paths: paths)
        }
        if let model = (json?["model"] as? [String: Any])?["id"] as? String,
           let size = ((json?["context_window"] as? [String: Any])?["context_window_size"] as? NSNumber)?.intValue {
            ContextWindows.record(model: model, size: size, paths: paths)
        }

        if let previous = try? String(contentsOf: paths.previousStatuslineFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !previous.isEmpty {
            return runPrevious(previous, input) ?? ""
        }
        guard let json else { return "" }
        return compactLine(json)
    }

    /// One small file per session, rewritten only when the percentage changes.
    static func recordContext(_ used: Double, sessionId: String, paths: ClaudePaths) {
        let file = paths.contextDir.appending(path: "\(sessionId).json")
        if let data = try? Data(contentsOf: file),
           let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           (saved["used"] as? NSNumber)?.doubleValue == used { return }
        if let data = try? JSONSerialization.data(withJSONObject: ["used": used]) {
            try? writeAtomically(data, to: file)
        }
    }

    /// Skips rewriting identical limits for a minute; each write wakes the menu bar app.
    static func needsWrite(_ limits: [String: Any], account: String?, paths: ClaudePaths, now: Date) -> Bool {
        guard let data = try? Data(contentsOf: paths.limitsFile),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ts = saved["ts"] as? Double,
              let savedLimits = saved["rate_limits"] as? [String: Any] else { return true }
        return now.timeIntervalSince1970 - ts >= 60 || saved["account"] as? String != account
            || !NSDictionary(dictionary: savedLimits).isEqual(to: limits)
    }

    static func compactLine(_ json: [String: Any]) -> String {
        var head: [String] = []
        if let model = (json["model"] as? [String: Any])?["display_name"] as? String { head.append(model) }
        let dir = ((json["workspace"] as? [String: Any])?["current_dir"] as? String) ?? json["cwd"] as? String
        var place = dir.map { URL(fileURLWithPath: $0).lastPathComponent }
        if let used = ((json["context_window"] as? [String: Any])?["used_percentage"] as? NSNumber)?.doubleValue {
            let gauge = bar(used) + " " + paint("\(percent(used))%", used)
            place = place.map { "\($0) \(gauge)" } ?? gauge
        }
        if let place { head.append(place) }

        var meters: [String] = []
        let limits = json["rate_limits"] as? [String: Any]
        for (key, label) in [("five_hour", "5h"), ("seven_day", "wk")] {
            if let used = ((limits?[key] as? [String: Any])?["used_percentage"] as? NSNumber)?.doubleValue {
                let value = used >= 70 ? paint("\(percent(used))%", used) : "\(percent(used))%"
                meters.append("\(dim(label)) \(paint(pie(used), used)) \(value)")
            }
        }
        if !meters.isEmpty { head.append(meters.joined(separator: "  ")) }
        return head.joined(separator: dim(" │ "))
    }

    static func pie(_ used: Double) -> String {
        let slices = ["○", "◔", "◑", "◕", "●"]
        return slices[min(4, max(0, Int((used / 25).rounded())))]
    }

    static func bar(_ used: Double, width: Int = 10) -> String {
        let filled = min(width, max(0, Int((used / 100 * Double(width)).rounded())))
        return paint(String(repeating: "■", count: filled), used) + dim(String(repeating: "⣿", count: width - filled))
    }

    private static func percent(_ used: Double) -> Int { Int(used.rounded(.down)) }

    /// Same thresholds as the menu bar: amber at 70%, red at 90%.
    private static func paint(_ text: String, _ used: Double) -> String {
        guard !text.isEmpty else { return "" }
        let code = used >= 90 ? "31" : used >= 70 ? "33" : "32"
        return "\u{1B}[\(code)m\(text)\u{1B}[0m"
    }

    private static func dim(_ text: String) -> String {
        text.isEmpty ? "" : "\u{1B}[2m\(text)\u{1B}[0m"
    }
}
