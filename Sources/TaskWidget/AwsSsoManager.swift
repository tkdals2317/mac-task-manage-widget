import AppKit
import Foundation
import TaskWidgetCore

// SSO 를 안 쓰는 사람에게는 aws 명령을 부르지 않게 config 의 sso-session 으로만 켬
@MainActor
final class AwsSsoManager: ObservableObject {
    enum Status { case unknown, loggedIn, needsLogin }

    @Published private(set) var enabled = false
    // enabled 인데 nil 이면 세션이 여러 개라 설정에서 골라야 함
    @Published private(set) var session: String?
    @Published private(set) var profile: String?
    @Published private(set) var status: Status = .unknown
    @Published private(set) var awsPath: String?
    @Published private(set) var loggingIn = false
    @Published private(set) var message: String?
    @Published private(set) var lastLogin: Date? = UserDefaults.standard.object(forKey: SettingsKey.awsSsoLastLogin) as? Date

    private var checkTask: Task<Void, Never>?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard !DemoFixtures.isOn else { return }
        Task { await check(allowAuto: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { Task { await self.check(allowAuto: false) } } }
        }
        // 화면만 꺼지고 잠자기는 안 하는 Mac 도 있어 화면이 켜질 때도 확인
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let me = self
                    // 네트워크가 올라올 시간을 두고 확인
                    Task { @MainActor in try? await Task.sleep(nanoseconds: 5_000_000_000); await me?.check(allowAuto: true) }
                }
            })
        }
    }

    // 자정·자리 비운 사이에 브라우저가 뜨지 않게 자동 로그인은 시작·깨어남 때만
    func check(allowAuto: Bool) async {
        guard await refreshStatus(), allowAuto, enabled, status == .needsLogin, !loggingIn, Settings.shared.awsSsoAutoLogin,
              UserDefaults.standard.string(forKey: SettingsKey.awsSsoAutoLoginDay) != AwsSso.day(),
              TabConfig.enabled(from: Settings.shared.enabledTabs, all: allTabs.map(\.id)).contains("teleport") else { return }
        await login(auto: true)
    }

    // 이번에 실제로 확인했을 때만 true (지난 상태로 자동 로그인을 정하지 않게)
    @discardableResult
    private func refreshStatus() async -> Bool {
        guard !DemoFixtures.isOn, !loggingIn else { return false }
        // 진행 중인 확인은 로그인 전에 시작했을 수 있어 끝난 뒤 새로 확인
        if let t = checkTask { await t.value }
        let t = Task { await self.runStatusCheck() }
        checkTask = t
        await t.value
        if checkTask == t { checkTask = nil }
        return true
    }

    private func runStatusCheck() async {
        let cfg = AwsSso.readConfig()
        let picked: String
        switch AwsSso.choose(sessions: cfg.sessions, saved: Settings.shared.awsSsoSession) {
        case .off: enabled = false; return
        case .choose: if session != nil { clearLastLogin() }; session = nil; status = .unknown; message = nil; enabled = true; return
        case .session(let s): picked = s
        }
        if picked != session { status = .unknown; message = nil }
        // 다른 세션의 로그인 시각을 이 세션 것처럼 보이지 않게
        if session != nil, picked != session { clearLastLogin() }
        session = picked
        profile = cfg.profiles[picked]
        var path = awsPath
        if path == nil { path = await Task.detached { AwsSso.locate() }.value }
        var next = Status.unknown
        if let aws = path, let p = profile {
            // stdout 에 자격 증명이 나오므로 종료 코드만 씀
            let r = await Task.detached { ProcessRunner.run(executable: aws, arguments: AwsSso.statusArguments(profile: p), timeout: 20) }.value
            next = r.status == 0 ? .loggedIn : .needsLogin
            if next == .needsLogin, status != .needsLogin {
                DiagLog.append("aws sso: status \(p) exit \(r.status)\(r.timedOut ? " timeout" : ""): \(AwsSso.stderrHead(r.stderr))")
            }
        }
        awsPath = path
        status = next
        if next == .loggedIn { message = nil }
        enabled = true
    }

    private func clearLastLogin() {
        lastLogin = nil
        UserDefaults.standard.removeObject(forKey: SettingsKey.awsSsoLastLogin)
    }

    func login(auto: Bool = false) async {
        guard !DemoFixtures.isOn, !loggingIn, let aws = awsPath, let session else { return }
        // 무시·실패해도 같은 날 브라우저를 다시 띄우지 않게 실행 전에 기록
        if auto { UserDefaults.standard.set(AwsSso.day(), forKey: SettingsKey.awsSsoAutoLoginDay) }
        DiagLog.append("aws sso: login \(auto ? "auto" : "manual")")
        loggingIn = true; message = nil
        let r = await Task.detached { ProcessRunner.run(executable: aws, arguments: AwsSso.loginArguments(session: session), timeout: 300) }.value
        loggingIn = false
        if r.status == 0 {
            lastLogin = Date()
            UserDefaults.standard.set(lastLogin, forKey: SettingsKey.awsSsoLastLogin)
        } else {
            message = r.timedOut ? "AWS 로그인 시간이 지났어요 (5분)" : "AWS 로그인에 실패했어요 (exit \(r.status))"
            DiagLog.append("aws sso: login failed exit \(r.status)\(r.timedOut ? " timeout" : ""): \(AwsSso.stderrHead(r.stderr))")
        }
        await refreshStatus()
    }
}
