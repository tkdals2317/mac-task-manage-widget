import AppKit
import SwiftUI
import TaskWidgetCore

let teleportDownloadURL = URL(string: "https://goteleport.com/download/")!

struct TeleportView: View {
    @ObservedObject var tp: TeleportManager
    @ObservedObject var aws: AwsSsoManager
    @Environment(\.fontScale) private var scale

    var body: some View {
        if tp.tshPath == nil {
            VStack(spacing: 8) {
                Text("tsh 가 설치되어 있지 않아요").font(.system(size: 13 * scale, weight: .semibold))
                Link("https://goteleport.com/download/", destination: teleportDownloadURL)
                    .font(.system(size: 12 * scale))
                Button("다시 찾기") { tp.locateTsh() }.controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !tp.isConfigured || tp.setupRequested {
            TeleportSetupView(tp: tp)
        } else {
            main
        }
    }

    private var main: some View {
        VStack(spacing: 0) {
            statusCard
            if aws.enabled { awsRow }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groups, id: \.name) { g in
                        let on = g.tunnels.filter { tp.state($0) == .connected }.count
                        Text("\(g.name)  \(on)/\(g.tunnels.count) 연결")
                            .font(.system(size: 11 * scale, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 10).padding(.bottom, 4)
                        ForEach(g.tunnels) { TunnelRow(tp: tp, tunnel: $0) }
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .themedScrollbar()
            Divider()
            HStack {
                if let m = tp.message {
                    Text(m).foregroundStyle(.red).lineLimit(2).help(m)
                    Button("로그") { NSWorkspace.shared.open(TeleportManager.loginLogURL) }.controlSize(.mini)
                }
                Spacer()
                if let d = tp.lastLogin { Text("마지막 로그인 \(Self.hm.string(from: d))").foregroundStyle(.secondary) }
            }
            .font(.system(size: 10.5 * scale))
            .padding(.horizontal, 12).padding(.vertical, 5)
        }
    }

    private static let hm: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    private var groups: [(name: String, tunnels: [TeleportTunnel])] {
        var order: [String] = []
        var map: [String: [TeleportTunnel]] = [:]
        for t in tp.config.tunnels {
            if map[t.group] == nil { order.append(t.group) }
            map[t.group, default: []].append(t)
        }
        return order.map { ($0, map[$0]!) }
    }

    private var statusCard: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if tp.loggedIn, let until = tp.validUntil {
                    Label("로그인됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        .font(.system(size: 12.5 * scale, weight: .semibold))
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(TeleportTsh.remainingText(until: until)).foregroundStyle(.green)
                    }
                    .font(.system(size: 11 * scale))
                } else {
                    Label(tp.validUntil == nil ? "로그인 필요" : "세션 만료", systemImage: "minus.circle")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 12.5 * scale, weight: .semibold))
                }
            }
            Spacer()
            if let b = tp.busy {
                ProgressView().controlSize(.small)
                Text(b).font(.system(size: 11 * scale)).foregroundStyle(.secondary)
            } else {
                // 지금 눌러야 할 버튼 하나만 진하게: 로그아웃이면 "다시 로그인", 아니면 "모두 연결".
                if !tp.loggedIn {
                    chip("arrow.right.circle.fill", "다시 로그인", .solid) { await tp.ensureLoggedIn(force: true, kind: "manual") }
                }
                chip("link", "모두 연결", tp.loggedIn ? .solid : .soft) { await tp.connectAll() }
                chip("xmark", "모두 끊기", .plain) { await tp.disconnectAll() }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var awsRow: some View {
        HStack(spacing: 6) {
            Group {
                if aws.session == nil {
                    Text("AWS SSO · 설정 > Teleport 에서 세션을 골라 주세요").foregroundStyle(.secondary)
                } else if aws.awsPath == nil {
                    Text("AWS SSO · aws CLI 를 찾지 못했어요").foregroundStyle(.secondary)
                } else if aws.profile == nil {
                    let m = "AWS SSO · 이 세션을 쓰는 프로필이 없어요 · ~/.aws/config 에 프로필을 추가해 주세요"
                    Text(m).foregroundStyle(.secondary).help(m)
                } else if aws.status == .loggedIn {
                    // 터미널에서 로그인했을 수 있어 오늘 ATM 이 한 로그인만 시각을 보여 줌
                    Text("AWS SSO · 로그인됨" + (aws.lastLogin.flatMap { Calendar.current.isDateInToday($0) ? $0 : nil }.map { " · 마지막 로그인 \(Self.hm.string(from: $0))" } ?? ""))
                        .foregroundStyle(.green)
                } else {
                    Text(aws.status == .needsLogin ? "AWS SSO · 로그인 필요" : "AWS SSO").foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            if let m = aws.message { Text(m).foregroundStyle(.red).lineLimit(1).help(m) }
            Spacer()
            if aws.loggingIn {
                ProgressView().controlSize(.small)
                Text("브라우저에서 허용을 눌러 주세요").foregroundStyle(.secondary)
            } else if aws.session != nil, aws.awsPath != nil, aws.status != .loggedIn {
                chip("arrow.right.circle.fill", "AWS 로그인", .solid) { await aws.login() }
            }
        }
        .font(.system(size: 11 * scale))
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func chip(_ icon: String, _ text: String, _ style: AccentChip.Style, _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: { AccentChip(icon: icon, text: text, style: style) }
            .buttonStyle(.plain)
    }
}

private struct TunnelRow: View {
    @ObservedObject var tp: TeleportManager
    let tunnel: TeleportTunnel
    @Environment(\.fontScale) private var scale

    var body: some View {
        let st = tp.state(tunnel)
        HStack(spacing: 8) {
            Circle().fill(color(st)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(tunnel.name).font(.system(size: 12.5 * scale, weight: .medium))
                // 앱은 브라우저·HTTP 클라이언트로 여는 주소라 scheme 까지 보여 DB 와 구분한다.
                Text("\(tunnel.kind == .app ? "http://" : "")localhost:\(String(tunnel.port)) · \(label(st))")
                    .font(.system(size: 10.5 * scale)).foregroundStyle(.secondary)
                    .lineLimit(1).help(label(st))
            }
            Spacer()
            if case .failed = st { Button("로그") { NSWorkspace.shared.open(tp.logURL(for: tunnel)) }.controlSize(.mini) }
            Toggle("", isOn: Binding(
                get: { st == .connected || st == .connecting },
                set: { on in Task { if on { await tp.connect(tunnel) } else { tp.disconnect(tunnel) } } }
            ))
            .toggleStyle(PillSwitch()).labelsHidden()
            .disabled(st == .connecting)
        }
        .padding(.vertical, 3)
    }

    private func color(_ s: TunnelState) -> Color {
        switch s {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .secondary.opacity(0.5)
        case .failed, .portInUse: return .red
        }
    }

    private func label(_ s: TunnelState) -> String {
        switch s {
        case .connected: return "연결됨"
        case .connecting: return "연결 중…"
        case .disconnected: return "끊김"
        case .failed(let m): return m
        case .portInUse: return "포트 사용 중 (다른 프로그램)"
        }
    }
}

/// 패널이 key 창이 아니면 기본 스위치가 회색(비활성)으로 그려진다. 상태가 늘 보이게 직접 그린다.
private struct PillSwitch: ToggleStyle {
    // 테마 색을 쓰면 켜짐 색은 강조색, 기본 테마는 초록 (연결 상태 점은 계속 초록).
    @Environment(\.atmAccent) private var accent
    @Environment(\.atmThemed) private var themed
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Capsule()
            .fill(configuration.isOn ? (themed ? accent : Color.green) : Color.secondary.opacity(0.3))
            .frame(width: 26, height: 15)
            .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                Circle().fill(.white).padding(2).shadow(radius: 0.5)
            }
            .opacity(enabled ? 1 : 0.6)
            .animation(.easeOut(duration: 0.15), value: configuration.isOn)
            .contentShape(Capsule())
            .onTapGesture { if enabled { configuration.isOn.toggle() } }
    }
}
