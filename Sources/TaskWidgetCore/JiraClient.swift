import Foundation

public enum JiraError: Error, Equatable {
    case unauthorized
    case badQuery(String)
    case http(Int)
    case network(String)
    /// 상태 전환 등 쓰기 요청 실패 (사용자에게 그대로 보여줄 메시지)
    case message(String)

    public var userMessage: String {
        switch self {
        case .unauthorized: return "토큰 확인 필요 (401/403)"
        case .badQuery(let m): return "JQL 오류: \(m)"
        case .http(let c): return "HTTP \(c)"
        case .network(let m): return "네트워크: \(m)"
        case .message(let m): return m
        }
    }
}

public struct JiraClient {
    public let baseURL: URL
    public let email: String
    public let token: String
    let session: URLSession

    public init(baseURL: URL, email: String, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.email = email
        self.token = token
        self.session = session
    }

    public static let defaultJQL = "assignee = currentUser() AND (fixVersion in unreleasedVersions() OR (fixVersion is EMPTY AND statusCategory != Done)) ORDER BY updated DESC"

    /// E2E 탭 "보고" 목록 (기획자용). 할 일 탭의 JQL 설정과 무관하다.
    public static let reporterJQL = "reporter = currentUser() AND statusCategory != Done ORDER BY updated DESC"

    public static func effectiveJQL(custom: String) -> String {
        let t = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? defaultJQL : t
    }

    // MARK: - Network

    public struct Page: Equatable {
        public let issues: [JiraIssue]
        /// 서버에 더 있는데 100건에서 잘렸는지 (isLast == false)
        public let truncated: Bool
    }

    public func fetchMyOpenIssues(jql: String) async throws -> Page {
        var comps = URLComponents(url: baseURL.appendingPathComponent("rest/api/3/search/jql"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "jql", value: jql),
            URLQueryItem(name: "fields", value: "summary,status,priority,updated,fixVersions"),
            URLQueryItem(name: "maxResults", value: "100"),
            // 상태 변경 팝오버가 열 때마다 기다리지 않게, 바꿀 수 있는 상태를 목록과 같이 받는다.
            URLQueryItem(name: "expand", value: "transitions"),
        ]
        // URLComponents 는 '+' 를 인코딩하지 않아 서버가 공백으로 읽는다. JQL 의 "C++" 같은 값 보호.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let data = try await get(comps.url!)
        return try Self.decodePage(data)
    }

    public func whoAmI() async throws -> String {
        struct Me: Decodable { let displayName: String }
        let data = try await get(baseURL.appendingPathComponent("rest/api/3/myself"))
        return try JSONDecoder().decode(Me.self, from: data).displayName
    }

    func get(_ url: URL) async throws -> Data {
        let (data, code) = try await send(url)
        switch code {
        case 200...299: return data
        case 401, 403: throw JiraError.unauthorized
        case 400: throw JiraError.badQuery(Self.errorMessage(data))
        default: throw JiraError.http(code)
        }
    }

    func send(_ url: URL, method: String = "GET", body: Data? = nil, contentType: String = "application/json",
              headers: [String: String] = [:], timeout: TimeInterval = 20) async throws -> (Data, Int) {
        let (data, resp) = try await exchange(url, method: method, body: body, contentType: contentType, headers: headers, timeout: timeout)
        return (data, resp?.statusCode ?? 0)
    }

    /// followRedirects 가 false 면 3xx 를 따라가지 않고 그 응답을 그대로 돌려준다 (Location 을 읽을 때).
    func exchange(_ url: URL, method: String = "GET", body: Data? = nil, contentType: String = "application/json",
                  headers: [String: String] = [:], timeout: TimeInterval = 20,
                  followRedirects: Bool = true) async throws -> (Data, HTTPURLResponse?) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        if body != nil { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.timeoutInterval = timeout
        req.setValue("Basic " + Data("\(email):\(token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req, delegate: followRedirects ? nil : NoRedirect())
        } catch {
            throw JiraError.network(error.localizedDescription)
        }
        return (data, resp as? HTTPURLResponse)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: - Transitions

    public func fetchTransitions(issueKey: String) async throws -> [JiraTransition] {
        let (data, code) = try await send(transitionsURL(issueKey))
        guard (200...299).contains(code) else { throw Self.transitionError(code) }
        return try Self.decodeTransitions(data)
    }

    public func transition(issueKey: String, transitionId: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["transition": ["id": transitionId]])
        let (_, code) = try await send(transitionsURL(issueKey), method: "POST", body: body)
        guard code == 204 else { throw Self.transitionError(code) }
    }

    private func transitionsURL(_ key: String) -> URL {
        baseURL.appendingPathComponent("rest/api/3/issue/\(key)/transitions")
    }

    static func transitionError(_ code: Int) -> JiraError {
        switch code {
        case 400: return .message("이 상태로 바꿀 수 없음 (필수 입력값이 필요할 수 있음 — Jira 에서 직접 변경)")
        case 401: return .message("토큰 만료 — 설정에서 토큰을 다시 입력하세요")
        case 403: return .message("권한 없음")
        case 404: return .message("이슈 없음")
        default: return .http(code)
        }
    }

    // MARK: - 댓글·첨부

    /// ADF 문서를 이슈 댓글로 남기고 댓글 id 를 돌려준다.
    @discardableResult
    public func addComment(issueKey: String, document: [String: Any]) async throws -> String {
        struct Created: Decodable { let id: String }
        let body = try JSONSerialization.data(withJSONObject: ["body": document])
        let (data, code) = try await send(try issueURL(issueKey, "comment"), method: "POST", body: body)
        guard (200...299).contains(code) else { throw Self.writeError(code, data: data, what: "댓글") }
        return (try? JSONDecoder().decode(Created.self, from: data))?.id ?? ""
    }

    /// 파일 하나를 이슈에 첨부하고 첨부 id 를 돌려준다 (응답을 못 읽으면 빈 값).
    @discardableResult
    public func addAttachment(issueKey: String, fileName: String, mime: String, data file: Data) async throws -> String {
        struct Created: Decodable { let id: String }
        let boundary = "atm-\(UUID().uuidString)"
        let body = Self.multipart(boundary: boundary, fileName: fileName, mime: mime, data: file)
        // X-Atlassian-Token 이 없으면 Jira 가 첨부 요청을 거절한다 (XSRF 검사).
        let (data, code) = try await send(try issueURL(issueKey, "attachments"), method: "POST", body: body,
                                          contentType: "multipart/form-data; boundary=\(boundary)",
                                          headers: ["X-Atlassian-Token": "no-check"], timeout: 120)
        guard (200...299).contains(code) else { throw Self.writeError(code, data: data, what: "첨부") }
        return (try? JSONDecoder().decode([Created].self, from: data))?.first?.id ?? ""
    }

    /// 첨부의 Media 파일 id. 댓글(ADF) 안에 이미지로 넣을 때 쓴다. 알아내지 못하면 nil.
    /// 첨부 내려받기 주소가 `api.media.atlassian.com/file/<id>/binary` 로 넘겨 주는 Location 에서 읽고, 따라가지는 않는다.
    public func mediaFileId(attachmentId: String) async -> String? {
        guard !attachmentId.isEmpty, attachmentId.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let url = baseURL.appendingPathComponent("rest/api/3/attachment/content/\(attachmentId)")
        guard let (_, resp) = try? await exchange(url, followRedirects: false), let resp, (300...399).contains(resp.statusCode)
        else { return nil }
        return Self.mediaFileId(location: resp.value(forHTTPHeaderField: "Location"))
    }

    /// `.../file/<uuid>/binary?...` 에서 uuid. 모양이 다르면 nil.
    static func mediaFileId(location: String?) -> String? {
        guard let location, let parts = URL(string: location)?.path.split(separator: "/"),
              let i = parts.firstIndex(of: "file"), i + 1 < parts.count else { return nil }
        let id = String(parts[i + 1])
        return UUID(uuidString: id) == nil ? nil : id
    }

    /// 주소에 넣기 전에 이슈 키 모양인지 본다 (경로 조작 방지).
    private func issueURL(_ key: String, _ tail: String) throws -> URL {
        guard E2EIssueKeys.isKey(key) else { throw JiraError.message("이슈 키가 올바르지 않아요 (\(key))") }
        return baseURL.appendingPathComponent("rest/api/3/issue/\(key)/\(tail)")
    }

    static func multipart(boundary: String, fileName: String, mime: String, data: Data) -> Data {
        // "\r\n" 은 Character 하나라 isNewline 으로 거른다 (헤더에 줄이 끼어들지 않게).
        let name = fileName.filter { !$0.isNewline && $0 != "\"" && $0 != "\\" }
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mime)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    static func writeError(_ code: Int, data: Data, what: String) -> JiraError {
        switch code {
        case 400: return .message("Jira 가 \(what) 요청을 받아 주지 않았어요 (\(errorMessage(data)))")
        case 401: return .message("토큰 만료 — 설정에서 토큰을 다시 입력하세요")
        case 403: return .message("이 이슈에 \(what) 권한이 없어요")
        case 404: return .message("이슈를 찾지 못했어요 (없거나 볼 권한이 없어요)")
        case 413: return .message("너무 커서 Jira 가 받지 않았어요 (\(what))")
        default: return .http(code)
        }
    }

    struct TransitionsResponse: Decodable {
        struct T: Decodable {
            struct To: Decodable { let name: String; let statusCategory: Category? }
            let id: String; let name: String; let to: To
        }
        let transitions: [T]
    }

    static func decodeTransitions(_ data: Data) throws -> [JiraTransition] {
        try JSONDecoder().decode(TransitionsResponse.self, from: data).transitions.map(transition)
    }

    static func transition(_ t: TransitionsResponse.T) -> JiraTransition {
        JiraTransition(id: t.id, name: t.name, toName: t.to.name, toCategory: t.to.statusCategory?.key ?? "")
    }

    static func errorMessage(_ data: Data) -> String {
        struct E: Decodable { let errorMessages: [String]? }
        return (try? JSONDecoder().decode(E.self, from: data))?.errorMessages?.first ?? "요청 오류"
    }

    // MARK: - Decoding

    struct SearchResponse: Decodable { let issues: [Issue]; let isLast: Bool? }
    struct Issue: Decodable { let key: String; let fields: Fields; let transitions: [TransitionsResponse.T]? }
    struct Fields: Decodable {
        let summary: String
        let status: Status
        let priority: Priority?
        let updated: String
        let fixVersions: [Version]?
    }
    struct Version: Decodable { let name: String }
    struct Status: Decodable { let name: String; let statusCategory: Category }
    struct Category: Decodable { let key: String }
    struct Priority: Decodable { let name: String }

    static let jiraDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return f
    }()

    public static func decodePage(_ data: Data) throws -> Page {
        let r = try JSONDecoder().decode(SearchResponse.self, from: data)
        let issues = r.issues.map { i in
            JiraIssue(id: i.key,
                      summary: i.fields.summary,
                      status: i.fields.status.name,
                      statusCategory: i.fields.status.statusCategory.key,
                      priority: i.fields.priority?.name,
                      updated: jiraDate.date(from: i.fields.updated) ?? .distantPast,
                      fixVersions: (i.fields.fixVersions ?? []).map(\.name),
                      transitions: i.transitions.map { $0.map(Self.transition) })
        }
        return Page(issues: issues, truncated: r.isLast == false)
    }

    public static func decodeSearch(_ data: Data) throws -> [JiraIssue] {
        try decodePage(data).issues
    }

    // MARK: - Display order

    static func categoryRank(_ key: String) -> Int {
        switch key {
        case "indeterminate": return 0
        case "new": return 1
        default: return 2
        }
    }

    public static func sortedForDisplay(_ issues: [JiraIssue]) -> [JiraIssue] {
        issues.sorted { a, b in
            let ra = categoryRank(a.statusCategory), rb = categoryRank(b.statusCategory)
            if ra != rb { return ra < rb }
            if a.status != b.status { return a.status < b.status }
            return a.updated > b.updated
        }
    }

    public struct Group: Equatable {
        public let status: String
        public let issues: [JiraIssue]
    }

    public static func grouped(_ issues: [JiraIssue]) -> [Group] {
        var out: [Group] = []
        for i in sortedForDisplay(issues) {
            if let last = out.last, last.status == i.status {
                out[out.count - 1] = Group(status: last.status, issues: last.issues + [i])
            } else {
                out.append(Group(status: i.status, issues: [i]))
            }
        }
        return out
    }
}
