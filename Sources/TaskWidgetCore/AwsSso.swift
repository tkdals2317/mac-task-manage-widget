import Foundation

// 자격 증명은 aws CLI 가 관리하고 ATM 은 명령만 부름
public enum AwsSso {
    public struct Config: Equatable {
        public var sessions: [String] = []
        // 세션마다 그 세션을 쓰는 첫 프로필 (export-credentials 로 상태를 볼 때 필요)
        public var profiles: [String: String] = [:]
    }

    public enum Choice: Equatable { case off, choose, session(String) }

    public static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aws/config")
    }

    public static func parseConfig(_ text: String) -> Config {
        var cfg = Config()
        var current: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                let words = line.dropFirst().dropLast().split(whereSeparator: \.isWhitespace).map(String.init)
                if words.count == 2, words[0] == "sso-session", !cfg.sessions.contains(words[1]) { cfg.sessions.append(words[1]) }
                current = words == ["default"] ? "default" : (words.count == 2 && words[0] == "profile" ? words[1] : nil)
                continue
            }
            guard let name = current, let eq = line.firstIndex(of: "="),
                  line[..<eq].trimmingCharacters(in: .whitespaces) == "sso_session" else { continue }
            let session = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if cfg.profiles[session] == nil { cfg.profiles[session] = name }
        }
        return cfg
    }

    // 파일이 없으면 세션 없음 (SSO 를 안 쓰는 사람)
    public static func readConfig(url: URL = configURL) -> Config {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return Config() }
        return parseConfig(text)
    }

    // 고른 세션이 config 에서 지워졌으면 고른 적 없는 것처럼 다룸
    public static func choose(sessions: [String], saved: String) -> Choice {
        if sessions.contains(saved) { return .session(saved) }
        if sessions.count == 1 { return .session(sessions[0]) }
        return sessions.isEmpty ? .off : .choose
    }

    public static func locate(shellLookup: () -> String? = { ClaudeRunner.loginShellLookup(command: "aws") }) -> String? {
        if let p = shellLookup(), p.hasPrefix("/"), ClaudeRunner.isExe(p) { return p }
        return ["/opt/homebrew/bin/aws", "/usr/local/bin/aws"].first(where: ClaudeRunner.isExe)
    }

    // 캐시 파일 expiresAt 은 1시간짜리 access token 만료라 12시간 세션 상태는 명령 성공 여부로 판단
    public static func statusArguments(profile: String) -> [String] {
        ["configure", "export-credentials", "--profile", profile, "--format", "process"]
    }

    public static func loginArguments(session: String) -> [String] { ["sso", "login", "--sso-session", session] }

    // 자동 로그인을 로컬 날짜 기준 하루 한 번으로 묶는 데 씀
    public static func day(_ d: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    public static func stderrHead(_ s: String, limit: Int = 200) -> String {
        String(s.split(whereSeparator: \.isNewline).joined(separator: " / ").prefix(limit))
    }
}
