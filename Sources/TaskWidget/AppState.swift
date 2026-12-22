import Combine
import SwiftUI
import TaskWidgetCore

@MainActor
final class AppState: ObservableObject {
    @Published var todos: [Todo]
    @Published var jiraIssues: [JiraIssue] = []
    @Published var jiraError: String?
    @Published var jiraUpdatedAt: Date?
    @Published var jiraLoading = false
    @Published var jiraConfigured = false
    @Published var jiraTruncated = false
    /// E2E 탭 "보고" 목록 (내가 보고한 미완료 이슈). 할 일 탭 목록과 따로 가져온다.
    @Published var reporterIssues: [JiraIssue] = []
    @Published var reporterError: String?
    @Published var reporterUpdatedAt: Date?
    @Published var reporterLoading = false
    @Published var reporterTruncated = false
    @Published var summary: Summary?
    @Published var worklogRaw: String?
    @Published var summaryDay = Date()
    @Published var summaryGenerating = false
    @Published var summaryError: String?
    @Published var weeklySummary: Summary?
    @Published var tagConfig: TagConfig
    @Published var updateStatus: UpdateStatus?
    @Published var updateError: String?
    @Published var updating = false
    /// ⌘N: TasksView 가 보이면 새 할 일 입력칸에 포커스를 주고 내린다.
    @Published var focusNewTodo = false
    @Published var checkingUpdates = false
    let buildInfo = BuildInfo(infoDictionary: Bundle.main.infoDictionary ?? [:])
    private var updateErrorFromCheck = false
    // 마지막 업데이트 확인 시도 시각(성공/실패 무관). 패널을 열 때 너무 잦은 확인을 막는 데 쓴다.
    private var lastUpdateCheckAt: Date?
    let todoStore: TodoStore
    let tagStore = TagStore()
    let teleport = TeleportManager()
    let aws = AwsSsoManager()
    let notes = NotesModel()
    let pr = PRModel()
    let e2e = E2EModel()
    private var prSub: AnyCancellable?
    private var e2eSub: AnyCancellable?

    /// Jira 탭을 안 열어도 18시 자동 요약이 키를 알도록 마지막으로 본 프로젝트 접두사를 저장해 둔다.
    nonisolated static let jiraPrefixesKey = "jiraProjectPrefixes"

    /// runner 는 호출 시점의 설정(모델, 경로)을 읽는다.
    let summaryService = SummaryService(instructions: {
        let s = Settings.shared.summaryInstructions
        return s.isEmpty ? nil : s
    }, jiraProjectKeys: { Set(UserDefaults.standard.stringArray(forKey: jiraPrefixesKey) ?? []) }) { prompt in
        let s = Settings.shared
        return try ClaudeRunner(configuredPath: s.claudePath, model: s.claudeModel).run(prompt: prompt)
    }

    init(todoStore: TodoStore = TodoStore()) {
        self.todoStore = todoStore
        self.todos = todoStore.load()
        self.tagConfig = tagStore.load()
        enforceSingleSelect()
        consumeUpdateFailure()
        NotesModel.introduceTabIfNeeded()
        PRModel.introduceTabIfNeeded()
        E2EModel.introduceTabIfNeeded()
        // 탭 바 배지가 pr 의 변화를 따라가도록 (RootView 는 AppState 만 관찰한다)
        prSub = pr.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        // Jira 목록의 E2E 판정 뱃지가 검증 결과를 따라가도록
        e2eSub = e2e.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    // MARK: - Update

    private var updateLog: URL { Paths.logsDir.appendingPathComponent("update.log") }

    /// 직전 업데이트 스크립트가 실패했다면(로그 마지막 줄) 한 번 보여주고 로그를 보관용으로 옮긴다.
    private func consumeUpdateFailure() {
        guard let text = try? String(contentsOf: updateLog, encoding: .utf8),
              let last = text.split(separator: "\n").last, last.hasPrefix("UPDATE_FAILED") else { return }
        updateError = "직전 업데이트 실패: " + last.dropFirst("UPDATE_FAILED:".count).trimmingCharacters(in: .whitespaces)
        DiagLog.append(updateError ?? "")
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        try? FileManager.default.moveItem(at: updateLog,
            to: Paths.logsDir.appendingPathComponent("update-\(f.string(from: Date())).log"))
    }

    func checkForUpdates() async {
        let dir = buildInfo.sourceDir, ver = buildInfo.version
        guard !DemoFixtures.isOn, !dir.isEmpty, !checkingUpdates, !updating else { return }
        checkingUpdates = true
        lastUpdateCheckAt = Date()
        defer { checkingUpdates = false }
        let r = await Task.detached { Result { try Updater(sourceDir: dir).check(installedVersion: ver) } }.value
        switch r {
        case .success(let st):
            updateStatus = st
            if updateErrorFromCheck { updateError = nil; updateErrorFromCheck = false }
        case .failure(let e):
            updateError = (e as? UpdateError)?.userMessage ?? e.localizedDescription
            updateErrorFromCheck = true
            DiagLog.append("update check failed: \(updateError ?? "")")
        }
    }

    /// 마지막 확인 시도 후 minInterval 이상 지났을 때만 확인한다.
    func checkForUpdatesIfStale(minInterval: TimeInterval) async {
        if let last = lastUpdateCheckAt, Date().timeIntervalSince(last) < minInterval { return }
        await checkForUpdates()
    }

    func startUpdate() async {
        let dir = buildInfo.sourceDir
        guard !dir.isEmpty, !updating else { return }
        let dirty = await Task.detached { Result { try Updater(sourceDir: dir).hasLocalChanges() } }.value
        switch dirty {
        case .success(true): updateError = UpdateError.localChanges.userMessage; updateErrorFromCheck = false; return
        case .failure(let e):
            updateError = (e as? UpdateError)?.userMessage ?? e.localizedDescription; updateErrorFromCheck = false; return
        case .success(false): break
        }
        let script = Paths.logsDir.appendingPathComponent("update.sh")
        do {
            try Paths.ensureDirectories()
            try Updater.updateScript(sourceDir: dir, logPath: updateLog.path)
                .write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            // 앱이 make install 에 죽어도 스크립트가 살아남도록 sh 가 nohup 으로 백그라운드 실행하고 바로 돌아온다.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "nohup /bin/sh \(Updater.shellQuote(script.path)) >/dev/null 2>&1 &"]
            try p.run()
            updateError = nil
            updating = true
        } catch {
            updateError = "업데이트 실패: \(error.localizedDescription)"
            updateErrorFromCheck = false
            DiagLog.append("update start failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Inbox (TaskWidget --add-todo)

    private var inboxSource: DispatchSourceFileSystemObject?
    private var inboxTimer: Timer?

    /// 실행 시 한 번 읽고, inbox 폴더가 바뀔 때와 5초마다 다시 읽는다 (감시가 놓친 경우 대비).
    func startInbox() {
        try? FileManager.default.createDirectory(at: TodoInbox.dir, withIntermediateDirectories: true)
        let fd = open(TodoInbox.dir.path, O_EVTONLY)
        if fd >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.importInbox() } }
            src.setCancelHandler { close(fd) }
            src.resume()
            inboxSource = src
        }
        inboxTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.importInbox() }
        }
        importInbox()
    }

    func importInbox() {
        TodoInbox.importPending(config: tagConfig) { new in
            let known = Set(todos.map(\.id))
            let add = new.filter { !known.contains($0.id) }
            guard !add.isEmpty else { return }
            let before = todos
            todos.append(contentsOf: add)
            do { try todoStore.save(todos) } catch { todos = before; throw error }
        }
    }

    // MARK: - Todos

    /// byTag 는 호출하는 뷰가 @AppStorage 로 읽어 넘긴다 (토글 시 다시 그려지도록).
    func openTodos(byTag: Bool) -> [Todo] {
        TagSort.sorted(todos.filter { !$0.done }, config: tagConfig, byTag: byTag)
    }

    var doneTodos: [Todo] {
        todos.filter(\.done).sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
    }

    func addTodo(_ raw: String, memo: String = "") {
        guard let title = Todo.normalizedTitle(raw) else { return }
        todos.append(Todo(title: title, memo: memo))
        persistTodos()
    }

    func toggle(_ todo: Todo) {
        update(todo.id) { $0.toggleDone() }
    }

    // MARK: - Subtasks

    /// 행 펼침 상태 (메모리에만).
    @Published var expandedTodos: Set<UUID> = []

    func toggleExpanded(_ todo: Todo) {
        if !expandedTodos.insert(todo.id).inserted { expandedTodos.remove(todo.id) }
    }

    func addSubtask(_ todo: Todo, _ raw: String) {
        guard let t = Todo.normalizedTitle(raw) else { return }
        update(todo.id) { $0.subtasks.append(Subtask(title: t)) }
    }

    private func updateSub(_ todo: Todo, _ sub: Subtask, _ change: (inout Subtask) -> Void) {
        update(todo.id) { t in
            guard let i = t.subtasks.firstIndex(where: { $0.id == sub.id }) else { return }
            change(&t.subtasks[i])
        }
    }

    func toggleSubtask(_ todo: Todo, _ sub: Subtask) { updateSub(todo, sub) { $0.done.toggle() } }
    func setSubtaskDue(_ todo: Todo, _ sub: Subtask, _ key: String?) { updateSub(todo, sub) { $0.dueDate = key } }
    func renameSubtask(_ todo: Todo, _ sub: Subtask, _ raw: String) {
        guard let t = Todo.normalizedTitle(raw), t != sub.title else { return }
        updateSub(todo, sub) { $0.title = t }
    }
    func deleteSubtask(_ todo: Todo, _ sub: Subtask) {
        update(todo.id) { $0.subtasks.removeAll { $0.id == sub.id } }
    }

    func setDue(_ todo: Todo, _ dayKey: String?) {
        update(todo.id) { $0.dueDate = dayKey }
    }

    /// 제목 수정. 공백만이면 무시.
    func rename(_ todo: Todo, _ raw: String) {
        guard let title = Todo.normalizedTitle(raw), title != todo.title else { return }
        update(todo.id) { $0.title = title }
    }

    func setMemo(_ todo: Todo, _ memo: String) {
        guard memo != todo.memo else { return }
        update(todo.id) { $0.memo = memo }
    }

    func delete(_ todo: Todo) {
        todos.removeAll { $0.id == todo.id }
        persistTodos()
    }

    func clearDone() {
        todos.removeAll(where: \.done)
        persistTodos()
    }

    // MARK: - Tags

    func toggleTag(_ tagId: String, on todo: Todo) {
        let cfg = tagConfig
        update(todo.id) { $0.tagIds = cfg.toggled(tagId, in: $0.tagIds) }
    }

    @discardableResult
    func addTag(toGroup groupId: String, name: String, colorHex: String) -> Tag {
        let t = Tag(name: name, colorHex: colorHex)
        editGroup(groupId) { $0.tags.append(t) }
        return t
    }

    func updateTag(_ tag: Tag) {
        guard let gi = tagConfig.groups.firstIndex(where: { $0.tags.contains { $0.id == tag.id } }),
              let ti = tagConfig.groups[gi].tags.firstIndex(where: { $0.id == tag.id }) else { return }
        tagConfig.groups[gi].tags[ti] = tag
        persistTags()
    }

    func moveTags(in groupId: String, from: IndexSet, to: Int) {
        editGroup(groupId) { $0.tags.move(fromOffsets: from, toOffset: to) }
    }

    func deleteTag(_ id: String) {
        for gi in tagConfig.groups.indices { tagConfig.groups[gi].tags.removeAll { $0.id == id } }
        persistTags()
        stripUnknownTagIds()
    }

    @discardableResult
    func addGroup() -> TagGroup {
        let g = TagGroup(name: "새 그룹", selection: .multiple)
        tagConfig.groups.append(g)
        persistTags()
        return g
    }

    func renameGroup(_ id: String, _ name: String) {
        editGroup(id) { $0.name = name }
    }

    func moveGroup(_ id: String, by delta: Int) {
        guard let i = tagConfig.groups.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard tagConfig.groups.indices.contains(j) else { return }
        tagConfig.groups.swapAt(i, j)
        persistTags()
    }

    func deleteGroup(_ id: String) {
        tagConfig.groups.removeAll { $0.id == id }
        if tagConfig.sortGroupId == id { tagConfig.sortGroupId = tagConfig.groups.first?.id }
        persistTags()
        stripUnknownTagIds()
    }

    func setSelection(_ id: String, _ mode: TagSelection) {
        editGroup(id) { $0.selection = mode }
        if mode == .single { enforceSingleSelect() }
    }

    func setSortGroup(_ id: String) {
        tagConfig.sortGroupId = id
        persistTags()
    }

    func resetTags() {
        tagConfig = TagDefaults.config
        persistTags()
        stripUnknownTagIds()
    }

    private func editGroup(_ id: String, _ change: (inout TagGroup) -> Void) {
        guard let i = tagConfig.groups.firstIndex(where: { $0.id == id }) else { return }
        change(&tagConfig.groups[i])
        persistTags()
    }

    private func stripUnknownTagIds() {
        let known = Set(tagConfig.allTags.map(\.id))
        for i in todos.indices { todos[i].tagIds.removeAll { !known.contains($0) } }
        persistTodos()
    }

    /// 하나만 그룹에서 2개 이상 가진 할 일은 태그 순서상 첫 번째만 남긴다. 모르는 id 는 건드리지 않는다.
    private func enforceSingleSelect() {
        let known = Set(tagConfig.allTags.map(\.id))
        var changed = false
        for i in todos.indices {
            let ids = todos[i].tagIds
            let fixed = tagConfig.normalized(ids) + ids.filter { !known.contains($0) }
            if Set(fixed) != Set(ids) { todos[i].tagIds = fixed; changed = true }
        }
        if changed { persistTodos() }
    }

    private func persistTags() {
        do { try tagStore.save(tagConfig) } catch { NSLog("tags save failed: \(error)") }
    }

    private func update(_ id: UUID, _ change: (inout Todo) -> Void) {
        guard let i = todos.firstIndex(where: { $0.id == id }) else { return }
        change(&todos[i])
        persistTodos()
    }

    private func persistTodos() {
        do { try todoStore.save(todos) } catch { NSLog("todos save failed: \(error)") }
    }

    // MARK: - Jira

    private var cachedToken: (account: String, token: String)?

    /// 키체인 접근은 ACL 프롬프트로 무기한 블록될 수 있어 메인 스레드 밖에서만 한다.
    func jiraToken(for account: String) async -> String? {
        if let c = cachedToken, c.account == account { return c.token }
        let t = await Task.detached { SecretStore.get(service: Keychain.service, account: account) }.value
        if let t { cachedToken = (account, t) }
        return t
    }

    func setJiraToken(_ token: String, account: String) async throws {
        try await Task.detached { try SecretStore.set(token, service: Keychain.service, account: account) }.value
        cachedToken = (account, token)
    }

    /// 비밀 정보 저장 위치를 바꾸고 기존 값을 옮긴다. 실패하면 설정은 그대로. 옮긴 개수를 돌려준다.
    func switchSecretStorage(to kind: SecretStorageKind) async throws -> Int {
        let s = Settings.shared
        let email = s.jiraEmail, bbEmail = s.prBitbucketEmail
        let from = SecretStore.backend(for: SecretStorageKind(rawValue: s.secretStorage) ?? .keychain)
        let to = SecretStore.backend(for: kind)
        let moved = try await Task.detached {
            try SecretStore.migrate(items: SecretStore.knownItems(jiraEmail: email, bitbucketEmail: bbEmail), from: from, to: to)
        }.value
        s.secretStorage = kind.rawValue
        cachedToken = nil
        pr.resetCaches()
        teleport.reloadConfig()
        return moved
    }

    func refreshJira() async {
        // 데모: 토큰·네트워크 없이 fixture 로 채운다.
        if let issues = DemoFixtures.load("jira", as: [JiraIssue].self) {
            jiraConfigured = true
            jiraIssues = JiraClient.sortedForDisplay(issues)
            jiraTruncated = false
            jiraUpdatedAt = Date()
            jiraError = nil
            return
        }
        let s = Settings.shared
        let token = s.jiraEmail.isEmpty ? nil : await jiraToken(for: s.jiraEmail)
        jiraConfigured = token != nil
        guard let token else { return }
        guard !s.jiraBaseURL.trimmingCharacters(in: .whitespaces).isEmpty, let url = URL(string: s.jiraBaseURL) else {
            jiraError = "설정 > Jira 에서 Jira 주소를 입력하세요"; return
        }
        guard !jiraLoading else { return }
        jiraLoading = true
        defer { jiraLoading = false }
        let client = JiraClient(baseURL: url, email: s.jiraEmail, token: token)
        do {
            let page = try await client.fetchMyOpenIssues(jql: JiraClient.effectiveJQL(custom: s.jiraJQL))
            jiraIssues = JiraClient.sortedForDisplay(page.issues)
            jiraTruncated = page.truncated
            let prefixes = Set(page.issues.compactMap { $0.id.split(separator: "-").first.map(String.init) })
            if !prefixes.isEmpty { UserDefaults.standard.set(prefixes.sorted(), forKey: Self.jiraPrefixesKey) }
            jiraUpdatedAt = Date()
            jiraError = nil
        } catch let e as JiraError {
            // JiraClient 는 취소(URLError.cancelled)도 .network 로 감싸 던지므로 태스크 취소 여부로 거른다
            if Task.isCancelled { return }
            if case .unauthorized = e { cachedToken = nil }
            jiraError = e.userMessage
            DiagLog.append("jira refresh error: \(e.userMessage)")
        } catch {
            // 갱신 주기 변경/뷰 사라짐으로 .task 가 취소된 경우는 오류가 아님
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            jiraError = error.localizedDescription
            DiagLog.append("jira refresh error: \(error.localizedDescription)")
        }
    }

    func refreshReporterJira() async {
        if let issues = DemoFixtures.load("jira", as: [JiraIssue].self) {
            reporterIssues = JiraClient.sortedForDisplay(issues)
            reporterTruncated = false
            reporterUpdatedAt = Date()
            reporterError = nil
            return
        }
        guard !reporterLoading else { return }
        guard let client = await jiraClient() else {
            reporterError = "설정 > Jira 에서 주소·이메일·토큰을 입력하세요"; return
        }
        reporterLoading = true
        defer { reporterLoading = false }
        do {
            let page = try await client.fetchMyOpenIssues(jql: JiraClient.reporterJQL)
            reporterIssues = JiraClient.sortedForDisplay(page.issues)
            reporterTruncated = page.truncated
            reporterUpdatedAt = Date()
            reporterError = nil
        } catch let e as JiraError {
            if Task.isCancelled { return }
            if case .unauthorized = e { cachedToken = nil }
            reporterError = e.userMessage
            DiagLog.append("jira reporter refresh error: \(e.userMessage)")
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            reporterError = error.localizedDescription
            DiagLog.append("jira reporter refresh error: \(error.localizedDescription)")
        }
    }

    // MARK: - Confluence (노트 탭)

    /// 토큰을 보내도 되는 주소만: https + 호스트. 입력 도중의 반쪽 주소로 토큰이 나가지 않게 한다.
    static func confluenceURL(_ raw: String) -> URL? {
        guard let u = URL(string: raw.trimmingCharacters(in: .whitespaces)),
              u.scheme?.lowercased() == "https", let h = u.host, h.contains(".") else { return nil }
        return u
    }

    /// Jira 와 같은 이메일·토큰을 쓴다. 주소가 비어 있으면 아무것도 하지 않는다.
    func refreshConfluence() async {
        if let pages = DemoFixtures.load("confluence", as: [StarredPage].self) { notes.setDemoStarred(pages); return }
        let s = Settings.shared
        guard !s.confluenceBaseURL.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        guard let url = Self.confluenceURL(s.confluenceBaseURL) else {
            notes.setConfluenceError("Confluence 주소는 https:// 로 시작해야 해요"); return
        }
        guard !s.jiraEmail.isEmpty, let token = await jiraToken(for: s.jiraEmail) else {
            notes.setConfluenceError("Jira 토큰이 필요해요"); return
        }
        await notes.refreshConfluence(base: url, email: s.jiraEmail, token: token)
        if notes.starredError == ConfluenceError.unauthorized.userMessage { cachedToken = nil }
    }

    /// 설정 > 노트의 "연결 확인". 사람이 읽을 결과 문자열.
    func testConfluence(baseURL: String) async -> String {
        let s = Settings.shared
        guard let url = Self.confluenceURL(baseURL) else { return "https:// 로 시작하는 주소를 입력하세요" }
        guard !s.jiraEmail.isEmpty, let token = await jiraToken(for: s.jiraEmail) else { return "Jira 이메일·토큰을 먼저 저장하세요" }
        do {
            let n = try await ConfluenceClient.fetchStarred(baseURL: url, email: s.jiraEmail, token: token).count
            return "OK: \(n)개"
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return "" }
            return (error as? ConfluenceError)?.userMessage ?? error.localizedDescription
        }
    }

    // MARK: - Jira transition

    @Published var jiraBusyKeys: Set<String> = []

    private func jiraClient() async -> JiraClient? {
        let s = Settings.shared
        guard !s.jiraEmail.isEmpty, let token = await jiraToken(for: s.jiraEmail),
              let url = URL(string: s.jiraBaseURL.trimmingCharacters(in: .whitespaces)) else { return nil }
        return JiraClient(baseURL: url, email: s.jiraEmail, token: token)
    }

    /// 가능한 전환 목록. 실패하면 메시지를 담은 JiraError 를 던진다 (팝오버에서 인라인 표시).
    func loadTransitions(for key: String) async throws -> [JiraTransition] {
        if DemoFixtures.isOn { return jiraIssues.first { $0.id == key }?.transitions ?? [] }
        guard let c = await jiraClient() else { throw JiraError.message("Jira 설정 필요") }
        do { return try await c.fetchTransitions(issueKey: key) }
        catch {
            DiagLog.append("jira transitions error \(key): \((error as? JiraError)?.userMessage ?? error.localizedDescription)")
            throw error
        }
    }

    func transitionJira(_ key: String, to t: JiraTransition) async {
        guard !DemoFixtures.isOn else { return }
        guard let c = await jiraClient(), !jiraBusyKeys.contains(key) else { return }
        jiraBusyKeys.insert(key)
        defer { jiraBusyKeys.remove(key) }
        do {
            try await c.transition(issueKey: key, transitionId: t.id)
            DiagLog.append("jira transition \(key) -> \(t.toName)")
            jiraError = nil
        } catch {
            let m = (error as? JiraError)?.userMessage ?? error.localizedDescription
            jiraError = "\(key): \(m)"
            DiagLog.append("jira transition error \(key): \(m)")
            return
        }
        jiraLoading = false  // 진행 중 갱신이 있어도 바뀐 상태를 바로 다시 읽는다
        await refreshJira()
    }

    // MARK: - Summary

    func loadSummary(for day: Date) {
        summaryDay = day
        summary = summaryService.existing(for: day)
        worklogRaw = Worklog.raw(on: day)
    }

    /// 성공하면 true. 실패는 summaryError 에.
    @discardableResult
    func generateSummary(for day: Date, force: Bool) async -> Bool {
        guard !summaryGenerating else { return false }
        summaryGenerating = true
        summaryError = nil
        defer { summaryGenerating = false }
        let service = summaryService
        do {
            let s = try await Task.detached { try service.generate(for: day, force: force) }.value
            if Calendar.current.isDate(day, inSameDayAs: summaryDay) { summary = s }
            if force { SummaryEdits.clear(summaryService.summaryURL(for: day).lastPathComponent) }  // 다시 만들었으니 직접 수정 표시 해제
            return true
        } catch let e as SummaryError {
            summaryError = e.userMessage
            DiagLog.append("summary error: \(e.userMessage)")
        } catch {
            summaryError = error.localizedDescription
            DiagLog.append("summary error: \(error.localizedDescription)")
        }
        return false
    }

    // MARK: - Weekly summary

    func loadWeekly(for day: Date) {
        weeklySummary = summaryService.existingWeekly(for: day)
    }

    @discardableResult
    func generateWeekly(for day: Date, force: Bool) async -> Bool {
        guard !summaryGenerating else { return false }
        summaryGenerating = true
        summaryError = nil
        defer { summaryGenerating = false }
        let service = summaryService
        do {
            weeklySummary = try await Task.detached { try service.generateWeekly(weekContaining: day, force: force) }.value
            if force { SummaryEdits.clear(service.weeklyURL(for: day).lastPathComponent) }
            return true
        } catch let e as SummaryError {
            summaryError = e.userMessage
            DiagLog.append("summary error: \(e.userMessage)")
        } catch {
            summaryError = error.localizedDescription
            DiagLog.append("summary error: \(error.localizedDescription)")
        }
        return false
    }

    // MARK: - 직접 수정

    func summaryFileName(for day: Date, weekly: Bool) -> String {
        (weekly ? summaryService.weeklyURL(for: day) : summaryService.summaryURL(for: day)).lastPathComponent
    }

    /// 고친 요약을 파일에 쓰고 수정 시각을 남긴다. 화면에 떠 있는 요약이면 상태도 갱신.
    @discardableResult
    func saveSummaryEdit(_ markdown: String, for day: Date, weekly: Bool) -> Bool {
        do {
            let old = weekly ? weeklySummary : summary
            let s = try summaryService.save(markdown: markdown, for: day, weekly: weekly, generatedAt: old?.generatedAt)
            SummaryEdits.mark(summaryFileName(for: day, weekly: weekly))
            if weekly { weeklySummary = s }
            else if Calendar.current.isDate(day, inSameDayAs: summaryDay) { summary = s }
            return true
        } catch {
            summaryError = error.localizedDescription
            DiagLog.append("summary save error: \(error.localizedDescription)")
            return false
        }
    }
}
