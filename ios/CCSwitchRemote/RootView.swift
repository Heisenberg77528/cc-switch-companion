import SwiftUI
import UIKit

enum AppTab: Hashable {
    case overview
    case providers
    case failover
    case settings
}

struct RootView: View {
    @Environment(RemoteStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: AppTab

    init() {
        #if DEBUG
        switch ProcessInfo.processInfo.environment["CCSWITCH_REMOTE_QA_TAB"]?.lowercased() {
        case "providers": _selectedTab = State(initialValue: .providers)
        case "failover": _selectedTab = State(initialValue: .failover)
        case "settings": _selectedTab = State(initialValue: .settings)
        default: _selectedTab = State(initialValue: .overview)
        }
        #else
        _selectedTab = State(initialValue: .overview)
        #endif
    }

    var body: some View {
        Group {
            if !store.isUnlocked {
                LockView()
            } else if store.isConnected || !store.baseURL.isEmpty {
                connectedTabs
            } else {
                PairingView()
            }
        }
        .tint(AppTheme.accent)
        .overlay(alignment: .bottom) {
            if let message = store.confirmationMessage {
                ConfirmationToast(message: message) {
                    withAnimation(.easeOut(duration: 0.18)) {
                        store.confirmationMessage = nil
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, store.baseURL.isEmpty ? 24 : 88)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: store.confirmationMessage)
        .task {
            await store.unlock()
            guard store.isUnlocked, !store.baseURL.isEmpty else { return }
            await store.refresh()
        }
        .task(id: store.confirmationMessage) {
            guard let message = store.confirmationMessage else { return }
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled, store.confirmationMessage == message else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                store.confirmationMessage = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                store.lockIfNeeded()
            } else if !store.isUnlocked {
                Task { await store.unlock() }
            }
        }
        .alert("连接或操作失败", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var connectedTabs: some View {
        if #available(iOS 26.0, *) {
            tabs
                .tabBarMinimizeBehavior(.onScrollDown)
        } else {
            tabs
        }
    }

    private var tabs: some View {
        TabView(selection: $selectedTab) {
            HomeView(selectedTab: $selectedTab)
                .tabItem {
                    Label("总览", systemImage: "house")
                }
                .tag(AppTab.overview)

            ProvidersView()
                .tabItem {
                    Label("供应商", systemImage: "square.stack.3d.up")
                }
                .tag(AppTab.providers)

            FailoverView()
                .tabItem {
                    Label("故障转移", systemImage: "arrow.triangle.branch")
                }
                .tag(AppTab.failover)

            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
                .tag(AppTab.settings)
        }
    }
}

private struct ConfirmationToast: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(AppTheme.success)
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(AppTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(AppTheme.divider, lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
    }
}

struct LockView: View {
    @Environment(RemoteStore.self) private var store

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(AppTheme.accent)
                .frame(width: 64, height: 64)
                .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
            VStack(spacing: 6) {
                Text("CC Switch Remote")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text("已锁定")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            Button {
                Task { await store.unlock() }
            } label: {
                Label("使用面容 ID 解锁", systemImage: "faceid")
            }
            .buttonStyle(AppButtonStyle(kind: .primary))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.canvas.ignoresSafeArea())
    }
}

private enum AppTheme {
    static let canvas = adaptive(
        light: UIColor(red: 0.961, green: 0.957, blue: 0.945, alpha: 1),
        dark: UIColor(red: 0.067, green: 0.067, blue: 0.059, alpha: 1)
    )
    static let surface = adaptive(
        light: UIColor(red: 1, green: 1, blue: 1, alpha: 1),
        dark: UIColor(red: 0.106, green: 0.106, blue: 0.098, alpha: 1)
    )
    static let surfaceMuted = adaptive(
        light: UIColor(red: 0.937, green: 0.933, blue: 0.918, alpha: 1),
        dark: UIColor(red: 0.153, green: 0.149, blue: 0.137, alpha: 1)
    )
    static let ink = adaptive(
        light: UIColor(red: 0.141, green: 0.137, blue: 0.129, alpha: 1),
        dark: UIColor(red: 0.949, green: 0.941, blue: 0.918, alpha: 1)
    )
    static let inkSecondary = adaptive(
        light: UIColor(red: 0.376, green: 0.365, blue: 0.345, alpha: 1),
        dark: UIColor(red: 0.710, green: 0.690, blue: 0.651, alpha: 1)
    )
    static let divider = adaptive(
        light: UIColor(red: 0.855, green: 0.843, blue: 0.816, alpha: 1),
        dark: UIColor(red: 0.239, green: 0.231, blue: 0.212, alpha: 1)
    )
    static let accent = adaptive(
        light: UIColor(red: 0.671, green: 0.278, blue: 0.169, alpha: 1),
        dark: UIColor(red: 0.882, green: 0.431, blue: 0.290, alpha: 1)
    )
    static let accentStrong = adaptive(
        light: UIColor(red: 0.530, green: 0.180, blue: 0.100, alpha: 1),
        dark: UIColor(red: 1.000, green: 0.660, blue: 0.520, alpha: 1)
    )
    static let accentSoft = adaptive(
        light: UIColor(red: 0.949, green: 0.866, blue: 0.820, alpha: 1),
        dark: UIColor(red: 0.310, green: 0.157, blue: 0.110, alpha: 1)
    )
    static let success = adaptive(
        light: UIColor(red: 0.137, green: 0.435, blue: 0.302, alpha: 1),
        dark: UIColor(red: 0.318, green: 0.706, blue: 0.498, alpha: 1)
    )
    static let warning = adaptive(
        light: UIColor(red: 0.690, green: 0.416, blue: 0.106, alpha: 1),
        dark: UIColor(red: 0.933, green: 0.647, blue: 0.267, alpha: 1)
    )
    static let danger = adaptive(
        light: UIColor(red: 0.690, green: 0.180, blue: 0.180, alpha: 1),
        dark: UIColor(red: 0.933, green: 0.365, blue: 0.345, alpha: 1)
    )

    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light })
    }
}

private struct Panel<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(AppTheme.divider.opacity(0.7), lineWidth: 0.5)
            }
    }
}

private enum AppButtonKind: Equatable {
    case primary
    case secondary
    case destructive
}

private struct AppButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    let kind: AppButtonKind

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(background, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if kind != .primary {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(border, lineWidth: 0.75)
                }
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.42)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }

    private var foreground: Color {
        switch kind {
        case .primary: return .white
        case .secondary: return AppTheme.ink
        case .destructive: return AppTheme.danger
        }
    }

    private var background: Color {
        switch kind {
        case .primary: return AppTheme.accent
        case .secondary: return AppTheme.surfaceMuted
        case .destructive: return AppTheme.danger.opacity(0.10)
        }
    }

    private var border: Color {
        kind == .destructive ? AppTheme.danger.opacity(0.35) : AppTheme.divider
    }
}

private struct SectionTitle: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.headline)
                .foregroundStyle(AppTheme.ink)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
        }
    }
}

private struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .frame(minHeight: 24)
        .background(color.opacity(0.10), in: Capsule())
    }
}

private struct OperationFeedback: Equatable {
    enum Kind {
        case working
        case success
        case info
    }

    let kind: Kind
    let text: String
}

private struct HomeActivity: Identifiable {
    let appID: String
    let appName: String
    let event: FailoverEvent

    var id: String { appID + "|" + event.id }
}

private struct OperationFeedbackView: View {
    let feedback: OperationFeedback

    var body: some View {
        HStack(spacing: 8) {
            if feedback.kind == .working {
                ProgressView()
                    .controlSize(.small)
            } else if feedback.kind == .info {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(AppTheme.inkSecondary)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(AppTheme.success)
            }
            Text(feedback.text)
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct StaleDataBanner: View {
    let title: String
    let detail: String
    let isRefreshing: Bool
    let refresh: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.warning)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(action: refresh) {
                if isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .frame(width: 44, height: 44)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 7))
            .buttonStyle(.plain)
            .disabled(isRefreshing)
            .accessibilityLabel(isRefreshing ? "正在刷新" : "重新刷新")
        }
        .padding(12)
        .background(AppTheme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(AppTheme.warning.opacity(0.28), lineWidth: 0.75)
        }
    }
}

struct HomeView: View {
    @Environment(RemoteStore.self) private var store
    @Binding var selectedTab: AppTab
    @State private var openingAppID: String?
    @State private var feedback: OperationFeedback?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    connectionPanel
                    if let feedback {
                        OperationFeedbackView(feedback: feedback)
                    }
                    proxyCapabilitySection
                    applicationsSection
                    if selectedHomeApp?.supportsFailover != false, let failover = store.failover {
                        failoverSection(failover)
                    }
                    recentActivitySection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("总览")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await refreshOverview() }
        }
    }

    private var connectionPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 38, height: 38)
                        .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.hostName)
                            .font(.headline)
                            .foregroundStyle(AppTheme.ink)
                        if let lastUpdatedAt = store.lastUpdatedAt {
                            Text("更新于 \(lastUpdatedAt.formatted(date: .omitted, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(AppTheme.inkSecondary)
                        } else {
                            Text("尚未获取状态")
                                .font(.caption)
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                    }
                    Spacer()
                    StatusBadge(
                        text: connectionStatusText,
                        color: connectionStatusColor
                    )
                    Button {
                        Task { await refreshOverview() }
                    } label: {
                        if store.isLoading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .background(AppTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 7))
                    .buttonStyle(.plain)
                    .disabled(store.isLoading)
                    .accessibilityLabel(store.isLoading ? "正在刷新" : "刷新总览")
                }

                Divider().overlay(AppTheme.divider)

                HStack(spacing: 0) {
                    metric(
                        title: "本地代理",
                        value: proxyMetricValue
                    )
                    metricDivider
                    metric(
                        title: "应用接管",
                        value: takeoverMetricValue
                    )
                    metricDivider
                    metric(
                        title: "已配对设备",
                        value: pairedDevicesMetricValue
                    )
                }
            }
        }
    }

    private func metric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metricDivider: some View {
        Rectangle()
            .fill(AppTheme.divider)
            .frame(width: 0.5, height: 34)
            .padding(.horizontal, 10)
    }

    private var connectionStatusText: String {
        guard store.isConnected else { return "离线数据" }
        return store.statusIsFresh ? "已连接" : "部分可用"
    }

    private var connectionStatusColor: Color {
        store.isConnected && store.statusIsFresh ? AppTheme.success : AppTheme.warning
    }

    private var proxyMetricValue: String {
        guard let proxy = store.status?.proxy else { return "状态未知" }
        guard store.statusIsFresh else { return proxy.running ? "上次运行" : "上次停止" }
        guard proxy.runtimeStateIsKnown else { return "状态未知" }
        return proxy.running ? "运行中" : "已停止"
    }

    private var takeoverMetricValue: String {
        guard let status = store.status else { return "状态未知" }
        guard store.statusIsFresh else { return status.takeoverActive ? "上次开启" : "上次关闭" }
        return status.takeoverActive ? "已开启" : "未开启"
    }

    private var pairedDevicesMetricValue: String {
        guard store.statusIsFresh, let count = store.status?.connectedDevices else { return "--" }
        return String(count)
    }

    @ViewBuilder
    private var proxyCapabilitySection: some View {
        if store.apps.isEmpty || store.apps.contains(where: \.supportsProxy) {
            proxySection(store.status?.proxy)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(title: "代理控制")
                Panel {
                    Label("当前应用均不支持本地代理控制", systemImage: "info.circle")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.inkSecondary)
                }
            }
        }
    }

    private var selectedHomeApp: RemoteApp? {
        store.apps.first(where: { $0.id == store.selectedApp })
    }

    private func proxySection(_ proxy: ProxyStatus?) -> some View {
        let isFresh = store.statusIsFresh && proxy?.runtimeStateIsKnown == true
        let isRunning = proxy?.running == true
        return VStack(alignment: .leading, spacing: 8) {
            SectionTitle(
                title: "代理控制",
                trailing: isFresh ? "\(proxy?.activeConnections ?? 0) 个活动连接" : "等待状态刷新"
            )
            Panel {
                HStack(spacing: 12) {
                    Image(systemName: isFresh
                        ? (isRunning ? "point.3.connected.trianglepath.dotted" : "point.3.filled.connected.trianglepath.dotted")
                        : "questionmark.circle")
                        .font(.title3)
                        .foregroundStyle(isFresh && isRunning ? AppTheme.success : AppTheme.inkSecondary)
                        .frame(width: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本地代理")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Text(proxyStatusDetail(proxy, isFresh: isFresh))
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if isFresh, let proxy {
                        Button {
                            Task { await changeProxy(to: !proxy.running) }
                        } label: {
                            if store.isPending("proxy") {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(proxy.running ? "停止" : "启动", systemImage: proxy.running ? "stop.fill" : "play.fill")
                            }
                        }
                        .buttonStyle(AppButtonStyle(kind: proxy.running ? .secondary : .primary))
                        .disabled(store.isPending("proxy") || !store.isConnected)
                    } else {
                        StatusBadge(text: "待刷新", color: AppTheme.warning)
                    }
                }
            }
        }
    }

    private func proxyStatusDetail(_ proxy: ProxyStatus?, isFresh: Bool) -> String {
        guard let proxy else { return "尚未取得代理状态" }
        if store.statusIsFresh && !proxy.runtimeStateIsKnown {
            return "Mac 已启用代理，正在等待状态确认"
        }
        if isFresh {
            return proxy.running ? proxy.address + ":" + String(proxy.port) : "当前未运行"
        }
        return proxy.running
            ? "上次记录：" + proxy.address + ":" + String(proxy.port)
            : "上次记录：未运行"
    }

    private var applicationsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "应用", trailing: store.apps.isEmpty ? nil : "\(store.apps.count) 个")
            if store.apps.isEmpty {
                Panel {
                    emptyRow(icon: "square.stack.3d.up.slash", text: "暂无应用数据，请刷新后重试")
                }
            } else {
                ForEach(store.apps) { app in
                    appPanel(app)
                }
            }
        }
    }

    private func appPanel(_ app: RemoteApp) -> some View {
        let provider = store.currentProvider(for: app.id)
        let isFresh = store.providerSnapshotsAreFresh[app.id] == true
        let isRefreshing = store.isPending("home:\(app.id)")
        return Panel {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 10) {
                    Button {
                        Task { await openProviders(for: app) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: appSymbol(app))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                                .frame(width: 36, height: 36)
                                .background(
                                    AppTheme.accentSoft.opacity(0.72),
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.name)
                                    .font(.headline)
                                    .foregroundStyle(AppTheme.ink)
                                Text("当前供应商")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.inkSecondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(openingAppID != nil || !store.isConnected)

                    Button {
                        Task { await refreshHomeApp(app) }
                    } label: {
                        if isRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .background(AppTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 7))
                    .buttonStyle(.plain)
                    .disabled(isRefreshing || !store.isConnected)
                    .accessibilityLabel(isRefreshing ? "正在刷新 \(app.name)" : "刷新 \(app.name) 额度")
                }

                Divider().overlay(AppTheme.divider)

                HStack(alignment: .firstTextBaseline) {
                    Text(provider?.name ?? currentProviderFallback(for: app.id))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    StatusBadge(
                        text: isFresh ? "实时" : (provider == nil ? "待刷新" : "缓存"),
                        color: isFresh ? AppTheme.success : AppTheme.warning
                    )
                }

                if let provider {
                    UsageSummaryView(usage: provider.usage, compact: true)
                } else {
                    Text("尚未取得该应用的供应商与额度")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.inkSecondary)
                }

                HStack(spacing: 8) {
                    if let failover = store.failoverSnapshotsByApp[app.id] {
                        Label(
                            failover.enabled ? "故障转移已开启" : "故障转移未开启",
                            systemImage: failover.enabled ? "checkmark.shield.fill" : "shield"
                        )
                        .foregroundStyle(failover.enabled ? AppTheme.success : AppTheme.inkSecondary)
                    }
                    Spacer(minLength: 8)
                    Text(appUpdatedText(app.id, provider: provider))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .lineLimit(1)
                }
                .font(.caption)
            }
        }
    }

    private func currentProviderFallback(for appID: String) -> String {
        statusProviderID(for: appID) ?? "未检测到当前供应商"
    }

    private func statusProviderID(for appID: String) -> String? {
        store.status?.connectedApps.first(where: { $0.id == appID })?.currentProviderId
    }

    private func appUpdatedText(_ appID: String, provider: Provider?) -> String {
        if let refresh = provider?.usage.lastRefresh {
            return formattedRemoteUpdateText(
                refresh,
                isCached: store.providerSnapshotsAreFresh[appID] != true
            )
        }
        if let date = store.providerSnapshotUpdatedAt[appID] {
            return formattedUpdateText(
                date,
                isCached: store.providerSnapshotsAreFresh[appID] != true
            )
        }
        return "尚未更新"
    }

    private func failoverSection(_ status: FailoverStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "自动故障转移")
            Button {
                selectedTab = .failover
            } label: {
                Panel {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.title3)
                            .foregroundStyle(status.enabled ? AppTheme.success : AppTheme.inkSecondary)
                            .frame(width: 34)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(status.enabled ? "已启用" : "未启用")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.ink)
                            Text("队列中有 \(status.queue.count) 个供应商")
                                .font(.caption)
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.inkSecondary)
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }

    private var recentActivitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(
                title: "最近活动",
                trailing: recentActivities.isEmpty ? nil : "最近 \(recentActivities.count) 条"
            )
            Panel {
                if recentActivities.isEmpty {
                    emptyRow(icon: "clock.arrow.circlepath", text: "暂无故障转移或切换记录")
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(recentActivities.enumerated()), id: \.element.id) { index, activity in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: homeEventSucceeded(activity.event)
                                    ? "checkmark.circle.fill"
                                    : "exclamationmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(
                                        homeEventSucceeded(activity.event) ? AppTheme.success : AppTheme.warning
                                    )
                                    .frame(width: 24, height: 24)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(activity.appName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(AppTheme.ink)
                                        Spacer(minLength: 8)
                                        Text(formattedRemoteTimestamp(activity.event.timestamp))
                                            .font(.caption2)
                                            .foregroundStyle(AppTheme.inkSecondary)
                                            .lineLimit(1)
                                    }
                                    Text(homeEventRoute(activity.event))
                                        .font(.subheadline)
                                        .foregroundStyle(AppTheme.ink)
                                    Text(homeLocalizedEventReason(activity.event.reason))
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.inkSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(homeLocalizedEventResult(activity.event))
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(
                                            homeEventSucceeded(activity.event) ? AppTheme.success : AppTheme.warning
                                        )
                                }
                            }
                            .padding(.vertical, 9)
                            if index < recentActivities.count - 1 {
                                Divider().overlay(AppTheme.divider)
                            }
                        }
                    }
                }
            }
        }
    }

    private var recentActivities: [HomeActivity] {
        let activities = store.eventsByApp.flatMap { appID, events in
            let appName = store.apps.first(where: { $0.id == appID })?.name ?? appID
            return events.map { HomeActivity(appID: appID, appName: appName, event: $0) }
        }
        return Array(activities.sorted { lhs, rhs in
            parsedRemoteDate(lhs.event.timestamp) > parsedRemoteDate(rhs.event.timestamp)
        }.prefix(5))
    }

    private func parsedRemoteDate(_ value: String) -> Date {
        (try? Date(value, strategy: .iso8601)) ?? .distantPast
    }

    private func homeEventRoute(_ event: FailoverEvent) -> String {
        let values = [event.fromProvider, event.toProvider].compactMap { $0 }
        return values.isEmpty ? "故障转移状态变更" : values.joined(separator: " → ")
    }

    private func homeLocalizedEventResult(_ event: FailoverEvent) -> String {
        let lower = event.result.lowercased()
        let result = lower.contains("success") ? "成功" : lower.contains("fail") ? "失败" : event.result
        return event.retries > 0 ? "\(result) · 重试 \(event.retries) 次" : result
    }

    private func homeLocalizedEventReason(_ reason: String) -> String {
        let value = reason.lowercased()
        if value == "remote provider switch" { return "从 iPhone 手动切换供应商" }
        if value == "auto failover enabled" { return "已开启自动故障转移" }
        if value == "auto failover disabled" { return "已关闭自动故障转移" }
        if value.contains("too many requests") || value.contains("429") {
            return "请求过多（HTTP 429）"
        }
        if value.contains("timeout") { return "供应商响应超时" }
        if value.contains("unauthorized") || value.contains("401") { return "供应商认证失败" }
        return reason.isEmpty ? "Mac 未提供详细原因" : reason
    }

    private func homeEventSucceeded(_ event: FailoverEvent) -> Bool {
        let value = event.result.lowercased()
        return value.contains("success") || value.contains("成功")
    }

    private func emptyRow(icon: String, text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(AppTheme.inkSecondary)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(AppTheme.inkSecondary)
        }
        .padding(.vertical, 10)
    }

    private func appSymbol(_ app: RemoteApp) -> String {
        let key = (app.id + " " + app.name).lowercased()
        if key.contains("codex") || key.contains("code") { return "terminal" }
        if key.contains("desktop") { return "desktopcomputer" }
        if key.contains("gemini") { return "sparkles" }
        if key.contains("grok") { return "hammer" }
        return "app"
    }

    private func refreshOverview() async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在刷新 Mac 状态…")
        let completed = await store.refresh()
        feedback = completed && store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "状态已更新")
            : nil
    }

    private func changeProxy(to running: Bool) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: running ? "正在启动本地代理…" : "正在停止本地代理…")
        await store.proxy(running)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: running ? "本地代理已启动" : "本地代理已停止")
            : nil
    }

    private func refreshHomeApp(_ app: RemoteApp) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在刷新 \(app.name) 的额度…")
        await store.refreshHomeApp(app)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "\(app.name) 的额度已更新")
            : nil
    }

    private func openProviders(for app: RemoteApp) async {
        openingAppID = app.id
        store.errorMessage = nil
        store.selectedApp = app.id
        let completed = await store.refreshApp()
        openingAppID = nil
        if completed && store.errorMessage == nil {
            selectedTab = .providers
        }
    }
}

struct ProvidersView: View {
    @Environment(RemoteStore.self) private var store
    @State private var isChangingApp = false
    @State private var feedback: OperationFeedback?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    appSelector
                    if !providersAreFresh, !store.providers.isEmpty {
                        StaleDataBanner(
                            title: "正在显示上次供应商数据",
                            detail: providerStaleDetail,
                            isRefreshing: store.isPending("app:\(store.selectedApp)"),
                            refresh: { Task { await refreshCurrentApp() } }
                        )
                    }
                    if selectedRemoteApp?.supportsSwitching == false {
                        Label("此应用不支持从 iPhone 远程切换供应商。", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .padding(.horizontal, 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    actionBar
                    if let feedback {
                        OperationFeedbackView(feedback: feedback)
                    }
                    if isChangingApp {
                        Panel {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在读取供应商…")
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.inkSecondary)
                            }
                            .padding(.vertical, 8)
                        }
                    } else if store.providers.isEmpty {
                        emptyProviders
                    } else {
                        ForEach(store.providers) { provider in
                            providerPanel(provider)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .defaultScrollAnchor(providerQAInitialScrollAnchor)
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("供应商")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await refreshCurrentApp() }
        }
    }

    private var providerQAInitialScrollAnchor: UnitPoint {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CCSWITCH_REMOTE_QA_SCROLL_BOTTOM"] == "1" {
            return .bottom
        }
        #endif
        return .top
    }

    private var appSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "当前应用")
            Menu {
                ForEach(store.apps) { app in
                    Button {
                        Task { await selectApp(app) }
                    } label: {
                        if app.id == store.selectedApp {
                            Label(app.name, systemImage: "checkmark")
                        } else {
                            Text(app.name)
                        }
                    }
                }
            } label: {
                Panel {
                    HStack {
                        Image(systemName: "app.badge")
                            .foregroundStyle(AppTheme.accent)
                        Text(selectedAppName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Spacer()
                        if isChangingApp {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(isChangingApp || store.apps.isEmpty)
        }
    }

    private var actionBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                refreshAllUsageButton
                if hasHealthCheckableProviders {
                    checkAllHealthButton
                }
            }
            VStack(spacing: 8) {
                refreshAllUsageButton
                    .frame(maxWidth: .infinity)
                if hasHealthCheckableProviders {
                    checkAllHealthButton
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var refreshAllUsageButton: some View {
        Button {
            Task { await refreshAllUsage() }
        } label: {
            Group {
                if store.isPending("usage:all") {
                    ProgressView().controlSize(.small)
                } else {
                    Label("刷新全部额度", systemImage: "arrow.clockwise")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(AppButtonStyle(kind: .secondary))
        .disabled(store.isPending("usage:all") || store.isPending("health:all") || !store.isConnected)
    }

    private var checkAllHealthButton: some View {
        Button {
            Task { await checkAllHealth() }
        } label: {
            Group {
                if store.isPending("health:all") {
                    ProgressView().controlSize(.small)
                } else {
                    Label("全部健康检查", systemImage: "waveform.path.ecg")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(AppButtonStyle(kind: .secondary))
        .disabled(store.isPending("usage:all") || store.isPending("health:all") || !store.isConnected)
    }

    private var emptyProviders: some View {
        Panel {
            VStack(alignment: .leading, spacing: 7) {
                Label("暂无供应商数据", systemImage: "square.stack.3d.up.slash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text("请确认 Mac 在线，然后下拉刷新。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            .padding(.vertical, 6)
        }
    }

    private func providerPanel(_ provider: Provider) -> some View {
        let busy = isProviderBusy(provider)
        return Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Text(provider.name)
                                .font(.headline)
                                .foregroundStyle(AppTheme.ink)
                            if provider.active {
                                Text("当前")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(AppTheme.accentStrong)
                                    .padding(.horizontal, 6)
                                    .frame(minHeight: 20)
                                    .background(AppTheme.accentSoft, in: Capsule())
                            }
                        }
                        Text(provider.enabled ? localizedProviderType(provider.providerType) : "已停用")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                    }
                    Spacer()
                    HealthBadge(
                        health: provider.health,
                        isPassive: !provider.supportsHealthCheck
                    )
                }

                Divider().overlay(AppTheme.divider)
                if provider.supportsHealthCheck {
                    HealthDetailsView(health: provider.health)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(provider.healthCheckUnavailableMessage, systemImage: "info.circle")
                            .fixedSize(horizontal: false, vertical: true)
                        Text("实际转发记录")
                            .fontWeight(.semibold)
                            .foregroundStyle(AppTheme.ink)
                        HealthDetailsView(health: provider.health, isPassive: true)
                        Text("下拉刷新只同步这些记录；只有 CC Switch 记录到新的转发结果后才会改变。")
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                }
                Divider().overlay(AppTheme.divider)
                UsageSummaryView(usage: provider.usage)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        providerUsageButton(provider)
                        providerHealthButton(provider)
                        Spacer(minLength: 0)
                        providerSwitchButton(provider, expands: false)
                    }
                    VStack(spacing: 8) {
                        providerUsageButton(provider)
                        providerHealthButton(provider)
                        providerSwitchButton(provider, expands: true)
                    }
                }
                .disabled(busy || !provider.enabled || !store.isConnected)
            }
        }
    }

    private func providerUsageButton(_ provider: Provider) -> some View {
        Button {
            Task { await refreshUsage(provider) }
        } label: {
            Group {
                if store.isPending("usage:\(provider.id)") {
                    ProgressView().controlSize(.small)
                } else {
                    Label("刷新额度", systemImage: "arrow.clockwise")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(AppButtonStyle(kind: .secondary))
    }

    @ViewBuilder
    private func providerHealthButton(_ provider: Provider) -> some View {
        if provider.supportsHealthCheck {
            Button {
                Task { await checkHealth(provider) }
            } label: {
                Group {
                    if store.isPending("health:\(provider.id)") {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("健康检查", systemImage: "waveform.path.ecg")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(AppButtonStyle(kind: .secondary))
        }
    }

    @ViewBuilder
    private func providerSwitchButton(_ provider: Provider, expands: Bool) -> some View {
        if selectedRemoteApp?.supportsSwitching != false, !provider.active && provider.enabled {
            Button {
                Task { await switchProvider(provider) }
            } label: {
                Group {
                    if store.isPending("switch:\(provider.id)") {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("切换", systemImage: "arrow.left.arrow.right")
                    }
                }
                .frame(maxWidth: expands ? .infinity : nil)
            }
            .buttonStyle(AppButtonStyle(kind: .primary))
            .disabled(!providersAreFresh)
        }
    }

    private var selectedAppName: String {
        store.apps.first(where: { $0.id == store.selectedApp })?.name ?? store.selectedApp
    }

    private var selectedRemoteApp: RemoteApp? {
        store.apps.first(where: { $0.id == store.selectedApp })
    }

    private var hasHealthCheckableProviders: Bool {
        store.providers.contains { $0.enabled && $0.supportsHealthCheck }
    }

    private var providersAreFresh: Bool {
        store.providerSnapshotsAreFresh[store.selectedApp] == true
    }

    private var providerStaleDetail: String {
        guard let date = store.providerSnapshotUpdatedAt[store.selectedApp] else {
            return "请刷新后再切换供应商。"
        }
        return "\(formattedUpdateText(date, isCached: true))。请刷新后再切换供应商。"
    }

    private func isProviderBusy(_ provider: Provider) -> Bool {
        store.isPending("usage:\(provider.id)")
            || store.isPending("health:\(provider.id)")
            || store.isPending("switch:\(provider.id)")
    }

    private func selectApp(_ app: RemoteApp) async {
        guard app.id != store.selectedApp else { return }
        isChangingApp = true
        feedback = nil
        store.errorMessage = nil
        store.selectedApp = app.id
        let completed = await store.refreshApp()
        isChangingApp = false
        if completed && store.errorMessage == nil {
            feedback = OperationFeedback(kind: .success, text: "已切换到 \(app.name)")
        }
    }

    private func refreshCurrentApp() async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在刷新供应商…")
        let completed = await store.refreshApp()
        feedback = completed && store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "供应商状态已更新")
            : nil
    }

    private func refreshAllUsage() async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在刷新全部额度，这可能需要一些时间…")
        await store.refreshAllUsage()
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "全部额度已刷新")
            : nil
    }

    private func checkAllHealth() async {
        guard hasHealthCheckableProviders else {
            feedback = OperationFeedback(
                kind: .info,
                text: "当前供应商均不支持独立健康检查，请以实际请求状态为准。"
            )
            return
        }
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在检查全部供应商…")
        await store.checkAllHealth()
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "健康检查已完成")
            : nil
    }

    private func refreshUsage(_ provider: Provider) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在刷新 \(provider.name) 的额度…")
        await store.refreshUsage(provider)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "\(provider.name) 的额度已更新")
            : nil
    }

    private func checkHealth(_ provider: Provider) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在检查 \(provider.name)…")
        await store.checkHealth(provider)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "\(provider.name) 的健康状态已更新")
            : nil
    }

    private func switchProvider(_ provider: Provider) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在切换到 \(provider.name)…")
        await store.switchProvider(provider)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "已切换到 \(provider.name)")
            : nil
    }
}

struct FailoverView: View {
    @Environment(RemoteStore.self) private var store
    @State private var isChangingApp = false
    @State private var feedback: OperationFeedback?
    @State private var showsEnableConfirmation = false
    @State private var queueDropTargetID: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    appSelector
                    if selectedRemoteApp?.supportsFailover != false,
                       !failoverIsFresh,
                       store.failover != nil {
                        StaleDataBanner(
                            title: "正在显示上次故障转移数据",
                            detail: failoverStaleDetail,
                            isRefreshing: store.isPending("app:\(store.selectedApp)"),
                            refresh: { Task { await refreshFailover() } }
                        )
                    }
                    if let feedback {
                        OperationFeedbackView(feedback: feedback)
                    }
                    if isChangingApp {
                        Panel {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在读取故障转移设置…")
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.inkSecondary)
                            }
                            .padding(.vertical, 8)
                        }
                    } else if selectedRemoteApp?.supportsFailover == false {
                        Panel {
                            VStack(alignment: .leading, spacing: 7) {
                                Label("此应用不支持故障转移", systemImage: "shield.slash")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.ink)
                                Text("Mac Agent 已声明该应用没有可用的故障转移能力。")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.inkSecondary)
                            }
                        }
                    } else if let status = store.failover {
                        statusSection(status)
                        prerequisiteSection(status)
                        queueSection(status)
                        circuitBreakerSection(status)
                        eventsSection
                    } else {
                        Panel {
                            VStack(alignment: .leading, spacing: 7) {
                                Label("暂无故障转移状态", systemImage: "arrow.triangle.branch")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.ink)
                                Text("请确认 Mac 在线，然后下拉刷新。")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.inkSecondary)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("故障转移")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await refreshFailover() }
            .alert("启用自动故障转移？", isPresented: $showsEnableConfirmation) {
                Button("启用") {
                    Task { await setFailover(true) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("如果本地代理或应用接管尚未开启，Mac Agent 会尝试自动开启这些前置条件。供应商队列必须已配置。")
            }
        }
    }

    private var appSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "当前应用")
            Menu {
                ForEach(store.apps) { app in
                    Button {
                        Task { await selectApp(app) }
                    } label: {
                        if app.id == store.selectedApp {
                            Label(app.name, systemImage: "checkmark")
                        } else {
                            Text(app.name)
                        }
                    }
                }
            } label: {
                Panel {
                    HStack {
                        Image(systemName: "app.badge")
                            .foregroundStyle(AppTheme.accent)
                        Text(selectedAppName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Spacer()
                        if isChangingApp {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(isChangingApp || store.apps.isEmpty)
        }
    }

    private func statusSection(_ status: FailoverStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "自动故障转移")
            Panel {
                HStack(spacing: 12) {
                    Image(systemName: status.enabled ? "checkmark.shield.fill" : "shield.slash")
                        .font(.title3)
                        .foregroundStyle(status.enabled ? AppTheme.success : AppTheme.inkSecondary)
                        .frame(width: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(status.enabled ? "已启用" : "未启用")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Text(status.enabled ? "异常时将按队列自动切换" : "供应商异常时不会自动切换")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                    }
                    Spacer()
                    if store.isPending("failover") {
                        ProgressView().controlSize(.small)
                    }
                    Toggle("自动故障转移", isOn: Binding(
                        get: { status.enabled },
                        set: { value in
                            if value {
                                showsEnableConfirmation = true
                            } else {
                                Task { await setFailover(false) }
                            }
                        }
                    ))
                    .labelsHidden()
                    .disabled(store.isPending("failover") || !store.isConnected || !failoverIsFresh)
                }
            }
        }
    }

    private func prerequisiteSection(_ status: FailoverStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "运行条件", trailing: status.prerequisiteStatus.ready ? "已就绪" : "需要处理")
            Panel {
                VStack(spacing: 11) {
                    stateRow("本地代理", ready: status.prerequisiteStatus.proxyRunning)
                    Divider().overlay(AppTheme.divider)
                    stateRow("应用接管", ready: status.prerequisiteStatus.takeoverEnabled)
                    Divider().overlay(AppTheme.divider)
                    stateRow("供应商队列", ready: status.prerequisiteStatus.queueConfigured)
                    if !status.prerequisiteStatus.reasons.isEmpty {
                        Divider().overlay(AppTheme.divider)
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(status.prerequisiteStatus.reasons, id: \.self) { reason in
                                Label(localizedPrerequisite(reason), systemImage: "exclamationmark.circle")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.warning)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func stateRow(_ title: String, ready: Bool) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(AppTheme.ink)
            Spacer()
            StatusBadge(text: ready ? "正常" : "未就绪", color: ready ? AppTheme.success : AppTheme.warning)
        }
    }

    private func queueSection(_ status: FailoverStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(title: "切换队列", trailing: "\(status.queue.count) 个")
                if store.isPending("queue") {
                    ProgressView().controlSize(.small)
                }
            }
            Panel {
                VStack(spacing: 0) {
                    if status.queue.isEmpty {
                        Text("队列为空，请先添加供应商。")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(status.queue.enumerated()), id: \.element.id) { index, item in
                            queueRow(item, index: index, count: status.queue.count)
                            if index < status.queue.count - 1 {
                                Divider()
                                    .overlay(AppTheme.divider)
                                    .padding(.leading, 34)
                            }
                        }
                    }

                    if !availableProviders.isEmpty {
                        if !status.queue.isEmpty {
                            Divider().overlay(AppTheme.divider)
                        }
                        Menu {
                            ForEach(availableProviders) { provider in
                                Button(provider.name) {
                                    Task { await addQueueProvider(provider) }
                                }
                            }
                        } label: {
                            Label("添加供应商", systemImage: "plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 11)
                                .contentShape(Rectangle())
                        }
                        .disabled(store.isPending("queue") || !store.isConnected || !failoverIsFresh)
                    }
                }
            }
        }
    }

    private func queueRow(_ item: FailoverQueueItem, index: Int, count: Int) -> some View {
        HStack(spacing: 10) {
            Text(String(index + 1))
                .font(.caption.weight(.bold))
                .foregroundStyle(AppTheme.inkSecondary)
                .frame(width: 24, height: 24)
                .background(AppTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.providerName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text(healthDetail(item.health))
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            Spacer(minLength: 6)
            Button(role: .destructive) {
                Task { await removeQueue(at: index, name: item.providerName) }
            } label: {
                Image(systemName: "trash")
                    .frame(width: 44, height: 44)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.danger)
            .buttonStyle(.plain)
            .disabled(store.isPending("queue") || !failoverIsFresh)
            .accessibilityLabel("移除 \(item.providerName)")

            Image(systemName: "line.3.horizontal")
                .font(.body.weight(.semibold))
                .foregroundStyle(AppTheme.inkSecondary)
                .frame(width: 32, height: 44)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 9)
        .background(
            queueDropTargetID == item.providerId ? AppTheme.accentSoft.opacity(0.72) : Color.clear,
            in: RoundedRectangle(cornerRadius: 7)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .draggable(item.providerId) {
            Label(item.providerName, systemImage: "line.3.horizontal")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8))
        }
        .dropDestination(for: String.self) { providerIDs, _ in
            guard
                failoverIsFresh,
                !store.isPending("queue"),
                let sourceID = providerIDs.first
            else { return false }
            return handleQueueDrop(sourceID: sourceID, targetID: item.providerId)
        } isTargeted: { isTargeted in
            queueDropTargetID = isTargeted ? item.providerId : nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityHint("按住并拖动可调整优先级")
        .accessibilityAction(named: "上移") {
            guard failoverIsFresh, index > 0, !store.isPending("queue") else { return }
            Task { await moveQueue(from: index, to: index - 1) }
        }
        .accessibilityAction(named: "下移") {
            guard failoverIsFresh, index < count - 1, !store.isPending("queue") else { return }
            Task { await moveQueue(from: index, to: index + 1) }
        }
    }

    private func circuitBreakerSection(_ status: FailoverStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "熔断器")
            Panel {
                VStack(spacing: 10) {
                    valueRow("失败阈值", value: "\(status.circuitBreaker.failureThreshold) 次")
                    Divider().overlay(AppTheme.divider)
                    valueRow("恢复阈值", value: "\(status.circuitBreaker.successThreshold) 次成功")
                    Divider().overlay(AppTheme.divider)
                    valueRow("恢复等待", value: "\(status.circuitBreaker.timeoutSeconds) 秒")
                    Divider().overlay(AppTheme.divider)
                    valueRow("错误率阈值", value: String(format: "%.0f%%", status.circuitBreaker.errorRateThreshold * 100))
                }
            }
        }
    }

    private var eventsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "最近事件", trailing: store.events.isEmpty ? nil : "\(store.events.count) 条")
            Panel {
                if store.events.isEmpty {
                    Text("暂无故障转移事件")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.vertical, 8)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(store.events.enumerated()), id: \.element.id) { index, event in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(eventRoute(event))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.ink)
                                    Spacer()
                                    Text(formattedEventTime(event.timestamp))
                                        .font(.caption2)
                                        .foregroundStyle(AppTheme.inkSecondary)
                                        .lineLimit(1)
                                }
                                Text(localizedEventReason(event.reason))
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.inkSecondary)
                                Text(localizedEventResult(event))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(eventSucceeded(event) ? AppTheme.success : AppTheme.warning)
                            }
                            .padding(.vertical, 9)
                            if index < store.events.count - 1 {
                                Divider().overlay(AppTheme.divider)
                            }
                        }
                    }
                }
            }
        }
    }

    private var selectedAppName: String {
        store.apps.first(where: { $0.id == store.selectedApp })?.name ?? store.selectedApp
    }

    private var selectedRemoteApp: RemoteApp? {
        store.apps.first(where: { $0.id == store.selectedApp })
    }

    private var failoverIsFresh: Bool {
        store.failoverSnapshotsAreFresh[store.selectedApp] == true
    }

    private var failoverStaleDetail: String {
        guard let date = store.failoverSnapshotUpdatedAt[store.selectedApp] else {
            return "请刷新后再更改开关或队列。"
        }
        return "\(formattedUpdateText(date, isCached: true))。请刷新后再更改开关或队列。"
    }

    private var availableProviders: [Provider] {
        let queued = Set(store.failover?.queue.map(\.providerId) ?? [])
        return store.providers.filter { $0.enabled && !queued.contains($0.id) }
    }

    private func valueRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(AppTheme.inkSecondary)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.ink)
        }
    }

    private func localizedPrerequisite(_ reason: String) -> String {
        let value = reason.lowercased()
        if value.contains("status could not be confirmed") {
            return "本地代理状态暂时无法确认，请刷新后重试"
        }
        if value.contains("proxy") { return "需要先启动本地代理" }
        if value.contains("takeover") { return "需要先开启应用接管" }
        if value.contains("queue") || value.contains("provider") { return "需要配置供应商队列" }
        return reason
    }

    private func healthDetail(_ health: HealthSnapshot) -> String {
        let status = localizedHealth(health.status)
        if let latency = health.latencyMs { return "\(status) · \(latency) 毫秒" }
        return status
    }

    private func eventRoute(_ event: FailoverEvent) -> String {
        let values = [event.fromProvider, event.toProvider].compactMap { $0 }
        return values.isEmpty ? "故障转移" : values.joined(separator: " → ")
    }

    private func localizedEventResult(_ event: FailoverEvent) -> String {
        let lower = event.result.lowercased()
        let result = lower.contains("success") ? "成功" : lower.contains("fail") ? "失败" : event.result
        return event.retries > 0 ? "\(result) · 重试 \(event.retries) 次" : result
    }

    private func localizedEventReason(_ reason: String) -> String {
        switch reason.lowercased() {
        case "remote provider switch":
            return "从 iPhone 手动切换供应商"
        case "auto failover enabled":
            return "已开启自动故障转移"
        case "auto failover disabled":
            return "已关闭自动故障转移"
        default:
            if reason.lowercased().contains("too many requests") || reason.contains("429") {
                return "请求过多（HTTP 429）"
            }
            return reason
        }
    }

    private func formattedEventTime(_ value: String) -> String {
        formattedRemoteTimestamp(value)
    }

    private func eventSucceeded(_ event: FailoverEvent) -> Bool {
        let value = event.result.lowercased()
        return value.contains("success") || value.contains("成功")
    }

    private func selectApp(_ app: RemoteApp) async {
        guard app.id != store.selectedApp else { return }
        isChangingApp = true
        feedback = nil
        store.errorMessage = nil
        store.selectedApp = app.id
        let completed = await store.refreshApp()
        isChangingApp = false
        if completed && store.errorMessage == nil {
            feedback = OperationFeedback(kind: .success, text: "已切换到 \(app.name)")
        }
    }

    private func refreshFailover() async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在刷新故障转移状态…")
        let completed = await store.refreshApp()
        feedback = completed && store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "故障转移状态已更新")
            : nil
    }

    private func setFailover(_ enabled: Bool) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: enabled ? "正在启用自动故障转移…" : "正在关闭自动故障转移…")
        await store.setFailover(enabled)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: enabled ? "自动故障转移已启用" : "自动故障转移已关闭")
            : nil
    }

    private func handleQueueDrop(sourceID: String, targetID: String) -> Bool {
        guard
            sourceID != targetID,
            let queue = store.failover?.queue,
            let sourceIndex = queue.firstIndex(where: { $0.providerId == sourceID }),
            let targetIndex = queue.firstIndex(where: { $0.providerId == targetID })
        else {
            queueDropTargetID = nil
            return false
        }
        queueDropTargetID = nil
        Task { await moveQueue(from: sourceIndex, to: targetIndex) }
        return true
    }

    private func moveQueue(from sourceIndex: Int, to targetIndex: Int) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在保存队列顺序…")
        let destination = sourceIndex < targetIndex ? targetIndex + 1 : targetIndex
        await store.moveQueue(from: IndexSet(integer: sourceIndex), to: destination)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "队列顺序已保存")
            : nil
    }

    private func removeQueue(at index: Int, name: String) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在从队列移除 \(name)…")
        await store.removeQueue(at: IndexSet(integer: index))
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "已从队列移除 \(name)")
            : nil
    }

    private func addQueueProvider(_ provider: Provider) async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在将 \(provider.name) 加入队列…")
        await store.addQueueProvider(provider)
        feedback = store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "已将 \(provider.name) 加入队列")
            : nil
    }
}

struct SettingsView: View {
    @Environment(RemoteStore.self) private var store
    @State private var showsPairing = false
    @State private var showsRemoteAccessSetup: Bool
    @State private var showsRemoteRevocationConfirmation = false
    @State private var showsLocalRemovalConfirmation = false
    @State private var feedback: OperationFeedback?

    init() {
        #if DEBUG
        _showsRemoteAccessSetup = State(
            initialValue: ProcessInfo.processInfo.environment["CCSWITCH_REMOTE_QA_REMOTE_ACCESS"] == "1"
        )
        #else
        _showsRemoteAccessSetup = State(initialValue: false)
        #endif
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    connectionSection
                    pairedDevicesSection
                    securitySection
                    aboutSection
                    Button(role: .destructive) {
                        showsRemoteRevocationConfirmation = true
                    } label: {
                        if store.isPending("device:current") {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Label("撤销此设备并移除 Mac", systemImage: "rectangle.portrait.and.arrow.right")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(AppButtonStyle(kind: .destructive))
                    .disabled(store.isPending("device:current"))

                    Button {
                        showsLocalRemovalConfirmation = true
                    } label: {
                        Label("仅从此 iPhone 移除", systemImage: "iphone.slash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AppButtonStyle(kind: .secondary))
                    .disabled(store.isPending("device:current"))
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showsPairing) { PairingView(isSheet: true) }
            .sheet(isPresented: $showsRemoteAccessSetup) { RemoteAccessSetupView() }
            .confirmationDialog(
                "撤销此 iPhone 的授权并移除 Mac？",
                isPresented: $showsRemoteRevocationConfirmation,
                titleVisibility: .visible
            ) {
                Button("撤销授权并移除", role: .destructive) {
                    Task { await store.revokeCurrentDeviceAndRemoveMac() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("Mac Agent 会先撤销此 iPhone 的访问令牌；成功后才删除本机凭据。圈叉、Tailscale 和 CC Switch 均不受影响。")
            }
            .confirmationDialog(
                "仅从此 iPhone 移除 Mac？",
                isPresented: $showsLocalRemovalConfirmation,
                titleVisibility: .visible
            ) {
                Button("仅删除本机凭据", role: .destructive) {
                    if store.removeMacLocally() {
                        store.confirmationMessage = "已从此 iPhone 移除；Mac Agent 中的远端授权仍然有效"
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("这只会删除此 iPhone 钥匙串中的配对凭据，Mac Agent 中对应的授权仍然有效。仅在 Mac 暂时无法连接时使用，并请之后从其他已配对设备撤销它。")
            }
        }
    }

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "连接")
            Panel {
                VStack(spacing: 11) {
                    valueRow("Mac", value: store.hostName)
                    Divider().overlay(AppTheme.divider)
                    valueRow("状态", value: store.isConnected ? "已连接" : "离线")
                    Divider().overlay(AppTheme.divider)
                    valueRow("访问方式", value: connectionMode)
                    Divider().overlay(AppTheme.divider)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("服务器地址")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                        Text(store.baseURL)
                            .font(.footnote.monospaced())
                            .foregroundStyle(AppTheme.ink)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if isLocalAddress {
                        Divider().overlay(AppTheme.divider)
                        Label("当前是局域网地址，离开同一网络后将无法连接。远程访问需要使用 VPN、域名或安全隧道地址重新配对。", systemImage: "wifi")
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let feedback {
                        Divider().overlay(AppTheme.divider)
                        OperationFeedbackView(feedback: feedback)
                    }

                    Divider().overlay(AppTheme.divider)
                    HStack(spacing: 10) {
                        Button {
                            Task { await testConnection() }
                        } label: {
                            if store.isLoading {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("测试连接", systemImage: "bolt.horizontal.circle")
                            }
                        }
                        .buttonStyle(AppButtonStyle(kind: .secondary))
                        .disabled(store.isLoading)

                        Button {
                            showsPairing = true
                        } label: {
                            Label("配对新 Mac", systemImage: "plus")
                        }
                        .buttonStyle(AppButtonStyle(kind: .primary))
                    }

                    Divider().overlay(AppTheme.divider)
                    Button {
                        showsRemoteAccessSetup = true
                    } label: {
                        Label("设置外网访问", systemImage: "globe.asia.australia")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AppButtonStyle(kind: .secondary))
                }
            }
        }
    }

    private var pairedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "设备授权", trailing: pairedDeviceSummary)
            Panel {
                VStack(alignment: .leading, spacing: 11) {
                    Label("已配对设备不是实时在线设备", systemImage: "key.horizontal")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                    Text("这里统计的是 Mac Agent 中仍有效的配对授权。重新安装 App、清除数据、使用 Simulator 或重新配对，都可能留下重复记录。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider().overlay(AppTheme.divider)
                    NavigationLink {
                        PairedDevicesView()
                    } label: {
                        HStack {
                            Label("管理已配对设备", systemImage: "person.2.badge.gearshape")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(AppTheme.ink)
                }
            }
        }
    }

    private var pairedDeviceSummary: String {
        if store.pairedDevicesAreFresh {
            return "\(store.pairedDevices.count) 条授权"
        }
        if store.statusIsFresh, let count = store.status?.connectedDevices {
            return "\(count) 条授权"
        }
        return "等待刷新"
    }

    private var securitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "安全")
            Panel {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("使用面容 ID 锁定", isOn: Binding(
                        get: { store.requireBiometrics },
                        set: { enabled in Task { await store.setBiometrics(enabled) } }
                    ))
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.ink)
                    Text("配对凭据保存在本机钥匙串中。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                }
            }
        }
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "关于")
            Panel {
                VStack(spacing: 10) {
                    valueRow("CC Switch Remote", value: appVersion)
                    if let version = store.status?.ccSwitchVersion {
                        Divider().overlay(AppTheme.divider)
                        valueRow("CC Switch", value: version)
                    }
                    if let version = store.status?.agentVersion {
                        Divider().overlay(AppTheme.divider)
                        valueRow("Remote Agent", value: version)
                    }
                }
            }
        }
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }

    private var isLocalAddress: Bool {
        guard let host = URL(string: store.baseURL)?.host?.lowercased() else { return false }
        if host == "localhost" || host == "::1" || host.hasPrefix("127.") || host.hasPrefix("10.") || host.hasPrefix("192.168.") {
            return true
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 172 && (16...31).contains(parts[1])
    }

    private var connectionMode: String {
        guard let url = URL(string: store.baseURL), let host = url.host?.lowercased() else {
            return "未配置"
        }
        if isLocalAddress { return "仅局域网" }
        if url.scheme?.lowercased() == "https", host.hasSuffix(".ts.net") {
            return "Tailscale HTTPS"
        }
        if url.scheme?.lowercased() == "https" { return "自定义 HTTPS" }
        return "自定义地址"
    }

    private func valueRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(AppTheme.inkSecondary)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.ink)
                .multilineTextAlignment(.trailing)
        }
    }

    private func testConnection() async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在测试连接…")
        let completed = await store.refresh()
        feedback = completed && store.errorMessage == nil
            ? OperationFeedback(kind: .success, text: "连接正常，数据已更新")
            : nil
    }
}

private struct PairedDevicesView: View {
    @Environment(RemoteStore.self) private var store
    @State private var deviceToRevoke: PairedDevice?
    @State private var showsRevokeOthersConfirmation = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("这些是访问授权，不是在线设备", systemImage: "lock.shield")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Text("每条记录都对应一个仍有效的访问令牌。同一台 iPhone 在重新安装、清除数据、使用 Simulator 或重新配对后，可能出现多条授权。")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !store.pairedDevicesAreFresh, !store.pairedDevices.isEmpty {
                    Label("当前显示的是上次读取结果，请下拉刷新后再撤销。", systemImage: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(AppTheme.warning)
                }

                if store.pairedDevicesAreFresh, !hasIdentifiedCurrentDevice {
                    Label("当前 Mac Agent 未标识此 iPhone。出于安全考虑，“撤销其他授权”仍由 Agent 在服务端排除当前令牌。", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if otherAuthorizationCount > 0 {
                    Button(role: .destructive) {
                        showsRevokeOthersConfirmation = true
                    } label: {
                        if store.isPending("devices:others") {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Label(
                                "仅保留当前设备",
                                systemImage: "person.crop.circle.badge.checkmark"
                            )
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(AppButtonStyle(kind: .destructive))
                    .disabled(!store.pairedDevicesAreFresh || deviceManagementIsBusy)
                }

                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle(
                        title: "已配对设备",
                        trailing: pairedDeviceCountText
                    )

                    if store.isPending("devices:refresh"), store.pairedDevices.isEmpty {
                        Panel {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在读取设备授权…")
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.inkSecondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 64, alignment: .center)
                        }
                    } else if store.pairedDevicesAreFresh, store.pairedDevices.isEmpty {
                        Panel {
                            Label("没有可显示的设备授权", systemImage: "person.crop.circle.badge.questionmark")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.inkSecondary)
                                .frame(maxWidth: .infinity, minHeight: 64, alignment: .center)
                        }
                    } else if store.pairedDevices.isEmpty {
                        Panel {
                            Label(
                                store.errorMessage == nil
                                    ? "等待读取设备授权"
                                    : "暂时无法读取设备授权，请下拉刷新重试",
                                systemImage: store.errorMessage == nil
                                    ? "clock"
                                    : "exclamationmark.triangle"
                            )
                            .font(.subheadline)
                            .foregroundStyle(
                                store.errorMessage == nil
                                    ? AppTheme.inkSecondary
                                    : AppTheme.warning
                            )
                            .frame(maxWidth: .infinity, minHeight: 64, alignment: .center)
                        }
                    } else {
                        ForEach(store.pairedDevices) { device in
                            deviceRow(device)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("已配对设备")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refreshPairedDevices() }
        .task { await store.refreshPairedDevices() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.refreshPairedDevices() }
                } label: {
                    if store.isPending("devices:refresh") {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(deviceManagementIsBusy)
                .accessibilityLabel("刷新已配对设备")
            }
        }
        .confirmationDialog(
            "撤销这条设备授权？",
            isPresented: Binding(
                get: { deviceToRevoke != nil },
                set: { if !$0 { deviceToRevoke = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let deviceToRevoke {
                Button("撤销 \(deviceToRevoke.name) 的授权", role: .destructive) {
                    let device = deviceToRevoke
                    self.deviceToRevoke = nil
                    Task { await store.revokePairedDevice(device) }
                }
            }
            Button("取消", role: .cancel) { deviceToRevoke = nil }
        } message: {
            Text("对应的 App 安装将无法继续访问这台 Mac，需要重新配对。此操作不会影响圈叉、Tailscale 或 CC Switch。")
        }
        .confirmationDialog(
            "仅保留当前设备？",
            isPresented: $showsRevokeOthersConfirmation,
            titleVisibility: .visible
        ) {
            Button("撤销其他 \(otherAuthorizationCount) 条授权", role: .destructive) {
                Task { await store.revokeOtherPairedDevices() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("Mac Agent 会一次性撤销除当前 iPhone 外的全部授权。旧安装和 Simulator 将无法再访问这台 Mac，但不会影响圈叉、Tailscale 或 CC Switch。")
        }
    }

    private func deviceRow(_ device: PairedDevice) -> some View {
        let current = isCurrent(device)
        return Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 11) {
                    Image(systemName: current ? "iphone.gen3.circle.fill" : "iphone.gen3.circle")
                        .font(.title2)
                        .foregroundStyle(current ? AppTheme.success : AppTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                            .lineLimit(2)
                        Text("授权 ID：\(shortDeviceID(device.id))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(AppTheme.inkSecondary)
                    }
                    Spacer(minLength: 8)
                    if current {
                        StatusBadge(text: "当前设备", color: AppTheme.success)
                    }
                }

                Divider().overlay(AppTheme.divider)
                Label("配对时间：\(formattedRemoteTimestamp(device.pairedAt))", systemImage: "calendar")
                Label(
                    device.lastSeen.map { "最近使用：\(formattedRemoteTimestamp($0))" }
                        ?? "最近使用：尚无记录",
                    systemImage: "clock"
                )
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)

                if current {
                    Text("当前 iPhone 的授权请从设置页底部撤销。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                } else {
                    Button(role: .destructive) {
                        deviceToRevoke = device
                    } label: {
                        if store.isPending("device:\(device.id)") {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Label("撤销授权", systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(AppButtonStyle(kind: .destructive))
                    .disabled(
                        !store.pairedDevicesAreFresh
                            || !hasIdentifiedCurrentDevice
                            || deviceManagementIsBusy
                    )
                }
            }
        }
    }

    private var hasIdentifiedCurrentDevice: Bool {
        store.pairedDevices.contains(where: isCurrent)
    }

    private var otherAuthorizationCount: Int {
        guard store.pairedDevicesAreFresh else { return 0 }
        return max(store.pairedDevices.count - 1, 0)
    }

    private var pairedDeviceCountText: String {
        store.pairedDevicesAreFresh ? "\(store.pairedDevices.count) 条授权" : "等待刷新"
    }

    private var deviceManagementIsBusy: Bool {
        store.isPending("devices") || store.isPending("device")
    }

    private func isCurrent(_ device: PairedDevice) -> Bool {
        device.isCurrent || (store.currentDeviceID != nil && device.id == store.currentDeviceID)
    }

    private func shortDeviceID(_ id: String) -> String {
        id.count > 8 ? String(id.prefix(8)) : id
    }
}

private struct RemoteAccessSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode
    @State private var copiedCommand = false

    private enum Mode: String, CaseIterable, Identifiable {
        case tailscale = "Tailscale"
        case customHTTPS = "自定义 HTTPS"

        var id: String { rawValue }
    }

    private let tailscaleCommand = """
    ./scripts/start_remote_agent.sh check
    ./scripts/start_remote_agent.sh tailscale
    """

    init(startsWithCustomHTTPS: Bool = false) {
        _mode = State(initialValue: startsWithCustomHTTPS ? .customHTTPS : .tailscale)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("远程访问方式", selection: $mode) {
                        ForEach(Mode.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)

                    if mode == .tailscale {
                        tailscaleSection
                    } else {
                        customHTTPSSection
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(title: "安全要求")
                        Panel {
                            VStack(alignment: .leading, spacing: 9) {
                                Label("不要把 Agent 的 HTTP 端口直接暴露到公网", systemImage: "lock.shield")
                                Label("远程地址应使用有效的 HTTPS 证书", systemImage: "checkmark.seal")
                                Label("配对令牌仅保存在 iPhone 钥匙串中", systemImage: "key")
                            }
                            .font(.footnote)
                            .foregroundStyle(AppTheme.inkSecondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("外网访问")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var tailscaleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "推荐方式")
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    setupStep(1, title: "Mac 与 iPhone 安装 Tailscale", detail: "两台设备登录同一个 Tailnet。")
                    setupStep(2, title: "在 Mac 项目目录运行命令", detail: "Agent 会保持回环监听，并通过 Tailscale Serve 提供 Tailnet 内 HTTPS。")

                    HStack(spacing: 10) {
                        Text(tailscaleCommand)
                            .font(.caption.monospaced())
                            .foregroundStyle(AppTheme.ink)
                            .textSelection(.enabled)
                        Spacer(minLength: 6)
                        Button {
                            UIPasteboard.general.string = tailscaleCommand
                            copiedCommand = true
                        } label: {
                            Image(systemName: copiedCommand ? "checkmark" : "doc.on.doc")
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(copiedCommand ? AppTheme.success : AppTheme.accent)
                        .accessibilityLabel(copiedCommand ? "命令已复制" : "复制命令")
                    }
                    .padding(10)
                    .background(AppTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 7))

                    setupStep(3, title: "使用新的 HTTPS 地址重新配对", detail: "启动脚本会显示 MagicDNS 地址和新的配对信息；离开家庭网络后仍可通过 Tailscale 连接。")

                    Link(destination: URL(string: "https://tailscale.com/download")!) {
                        Label("打开 Tailscale 下载页面", systemImage: "arrow.up.right.square")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AppButtonStyle(kind: .secondary))
                }
            }
        }
    }

    private var customHTTPSSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: "自定义 HTTPS")
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    setupStep(1, title: "准备可信 HTTPS 地址", detail: "可使用自有域名、VPN 或安全隧道，证书必须能被 iPhone 验证。")
                    setupStep(2, title: "让入口转发到 Mac Agent", detail: "Agent 应继续只监听本机或受信任网络，不要直接开放明文 HTTP 到公网。")
                    setupStep(3, title: "在配对页填写 HTTPS 地址", detail: "重新生成配对码后，在“配对新 Mac”中填写远程 Base URL。")
                }
            }
        }
    }

    private func setupStep(_ number: Int, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(String(number))
                .font(.caption.weight(.bold))
                .foregroundStyle(AppTheme.accent)
                .frame(width: 24, height: 24)
                .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct PairingView: View {
    @Environment(RemoteStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var isSheet = false
    @State private var connectionMode: PairingConnectionMode?
    @State private var server = "http://"
    @State private var code = ""
    @State private var name = UIDevice.current.name
    @State private var pairingAttemptID = UUID().uuidString
    @State private var showsScanner = false
    @State private var showsRemoteAccessSetup = false
    @State private var feedback: OperationFeedback?
    @FocusState private var focusedField: Field?

    private enum Field {
        case server
        case code
        case name
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let connectionMode {
                        pairingForm(for: connectionMode)
                    } else {
                        connectionMethodPicker
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 24)
                .padding(.bottom, 30)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("CC Switch Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isSheet {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                }
            }
            .onAppear {
                if server == "http://", !store.baseURL.isEmpty {
                    server = store.baseURL
                }
            }
            .onChange(of: server) { _, _ in resetPairingAttempt() }
            .onChange(of: code) { _, _ in resetPairingAttempt() }
            .onChange(of: name) { _, _ in resetPairingAttempt() }
            .sheet(isPresented: $showsRemoteAccessSetup) {
                RemoteAccessSetupView(startsWithCustomHTTPS: connectionMode == .customHTTPS)
            }
            .sheet(isPresented: $showsScanner) {
                NavigationStack {
                    QRScannerView(
                        onScan: applyPairingURI,
                        onError: { message in
                            showsScanner = false
                            store.errorMessage = message
                        }
                    )
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle("扫描配对码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showsScanner = false }
                        }
                    }
                }
            }
        }
    }

    private var connectionMethodPicker: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("首次连接")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                Text("选择这台 iPhone 连接 Mac 的方式。稍后可以在设置中更改。")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                PairingMethodButton(
                    title: "局域网连接",
                    detail: "iPhone 与 Mac 在同一个 Wi-Fi 时使用",
                    symbol: "wifi",
                    badge: "简单"
                ) {
                    selectConnectionMode(.localNetwork)
                }

                PairingMethodButton(
                    title: "直接使用 Tailscale",
                    detail: "登录同一个 Tailnet，在外面也能安全访问",
                    symbol: "globe.asia.australia.fill",
                    badge: "推荐"
                ) {
                    selectConnectionMode(.tailscale)
                }

                PairingMethodButton(
                    title: "使用自定义 HTTPS",
                    detail: "适合已有可信域名、VPN 或安全隧道",
                    symbol: "network.badge.shield.half.filled",
                    badge: "高级"
                ) {
                    selectConnectionMode(.customHTTPS)
                }
            }

            Label("所有方式都需要 Mac 上的 Remote Agent 生成配对码。", systemImage: "lock.shield")
                .font(.footnote)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func pairingForm(for mode: PairingConnectionMode) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(mode.title)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        changeConnectionModeButton
                    }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(mode.title)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Spacer(minLength: 12)
                        changeConnectionModeButton
                    }
                }
                Text(mode.instructions)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if mode.requiresHTTPS {
                Panel {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(mode.remotePanelTitle, systemImage: "checkmark.shield.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Text(mode.remotePanelDetail)
                            .font(.footnote)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            focusedField = nil
                            showsRemoteAccessSetup = true
                        } label: {
                            Label(mode.setupButtonTitle, systemImage: "list.number")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(AppButtonStyle(kind: .secondary))
                    }
                }
            }

            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    fieldLabel("服务器地址")
                    TextField(mode.serverPlaceholder, text: $server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .focused($focusedField, equals: .server)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .code }
                        .textFieldStyle(PairingFieldStyle())

                    if mode.requiresHTTPS {
                        Label(
                            mode == .tailscale
                                ? "请输入 Agent 显示的 .ts.net HTTPS 地址"
                                : "远程连接必须使用 https:// 地址",
                            systemImage: "lock.fill"
                        )
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                    }

                    fieldLabel("配对码")
                    TextField("8 位配对码", text: $code)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .focused($focusedField, equals: .code)
                        .textFieldStyle(PairingFieldStyle())

                    fieldLabel("设备名称")
                    TextField("这台 iPhone", text: $name)
                        .focused($focusedField, equals: .name)
                        .submitLabel(.done)
                        .onSubmit { focusedField = nil }
                        .textFieldStyle(PairingFieldStyle())

                    Button {
                        focusedField = nil
                        showsScanner = true
                    } label: {
                        Label("扫描配对二维码", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AppButtonStyle(kind: .secondary))
                    .disabled(store.isPending("pair"))
                }
            }

            if let feedback {
                OperationFeedbackView(feedback: feedback)
            }

            Button {
                focusedField = nil
                Task { await connect() }
            } label: {
                if store.isPending("pair") {
                    HStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("正在连接…")
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text(mode.connectButtonTitle)
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(AppButtonStyle(kind: .primary))
            .disabled(!canConnect || store.isPending("pair"))
        }
        .transition(.opacity.combined(with: .move(edge: .trailing)))
    }

    private var changeConnectionModeButton: some View {
        Button("更改方式") {
            focusedField = nil
            feedback = nil
            withAnimation(.easeInOut(duration: 0.2)) {
                connectionMode = nil
            }
        }
        .font(.footnote.weight(.semibold))
    }

    private var canConnect: Bool {
        guard let url = try? APIClient.validatedBaseURL(server),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { return false }
        if connectionMode?.requiresHTTPS == true, scheme != "https" { return false }
        if connectionMode == .tailscale, !host.hasSuffix(".ts.net") { return false }
        if connectionMode == .localNetwork,
           (scheme != "http" || !isLocalNetworkHost(host)) {
            return false
        }
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValidCode = normalizedCode.utf8.count == 8
            && normalizedCode.utf8.allSatisfy { (48...57).contains($0) }
        return hasValidCode && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isLocalNetworkHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") || host == "::1" { return true }

        let ipv4 = host.split(separator: ".").compactMap { UInt8($0) }
        if ipv4.count == 4 {
            if ipv4[0] == 10 || ipv4[0] == 127 || ipv4[0] == 169 && ipv4[1] == 254 {
                return true
            }
            if ipv4[0] == 172, (16...31).contains(ipv4[1]) { return true }
            if ipv4[0] == 192, ipv4[1] == 168 { return true }
            return false
        }

        let value = host.lowercased()
        return value.hasPrefix("fc")
            || value.hasPrefix("fd")
            || (value.hasPrefix("fe8") || value.hasPrefix("fe9")
                || value.hasPrefix("fea") || value.hasPrefix("feb"))
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.inkSecondary)
    }

    private func connect() async {
        store.errorMessage = nil
        feedback = OperationFeedback(kind: .working, text: "正在联系 Mac Remote Agent…")
        let paired = await store.pair(
            server: server,
            code: code,
            deviceName: name,
            attemptID: pairingAttemptID
        )
        if paired {
            feedback = OperationFeedback(kind: .success, text: "配对成功")
            if isSheet { dismiss() }
        } else {
            feedback = nil
        }
    }

    private func selectConnectionMode(_ mode: PairingConnectionMode) {
        focusedField = nil
        feedback = nil
        let currentURL = URLComponents(string: server)
        let currentScheme = currentURL?.scheme?.lowercased()
        let currentHost = currentURL?.host?.lowercased()
        switch mode {
        case .localNetwork:
            if currentScheme != "http" {
                server = "http://"
            }
        case .tailscale:
            if currentScheme != "https" || currentHost?.hasSuffix(".ts.net") != true {
                server = "https://"
            }
        case .customHTTPS:
            if currentScheme != "https" || currentHost?.hasSuffix(".ts.net") == true {
                server = "https://"
            }
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            connectionMode = mode
        }
    }

    private func resetPairingAttempt() {
        pairingAttemptID = UUID().uuidString
    }

    private func applyPairingURI(_ value: String) {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "ccswitchremote",
              components.host?.lowercased() == "pair",
              let serverValue = components.queryItems?.first(where: { $0.name == "baseURL" })?.value,
              let codeValue = components.queryItems?.first(where: { $0.name == "code" })?.value,
              let parsedURL = try? APIClient.validatedBaseURL(serverValue) else {
            showsScanner = false
            store.errorMessage = "这不是有效的 CC Switch Remote 配对码。"
            return
        }
        server = parsedURL.absoluteString
        code = codeValue
        if parsedURL.scheme?.lowercased() == "https" {
            connectionMode = parsedURL.host?.lowercased().hasSuffix(".ts.net") == true
                ? .tailscale
                : .customHTTPS
        } else {
            connectionMode = .localNetwork
        }
        feedback = OperationFeedback(kind: .success, text: "已读取配对信息，请确认后连接")
        showsScanner = false
    }
}

private enum PairingConnectionMode: Equatable {
    case localNetwork
    case tailscale
    case customHTTPS

    var title: String {
        switch self {
        case .localNetwork: return "局域网连接"
        case .tailscale: return "Tailscale 连接"
        case .customHTTPS: return "自定义 HTTPS"
        }
    }

    var instructions: String {
        switch self {
        case .localNetwork:
            return "扫描 Mac 上局域网模式生成的二维码，或填写同一网络内的地址。"
        case .tailscale:
            return "扫描 Tailscale 模式生成的新二维码，首次配对后即可从 Tailnet 内访问。"
        case .customHTTPS:
            return "扫描远程入口生成的二维码，或填写可从外网访问的可信 HTTPS 地址。"
        }
    }

    var serverPlaceholder: String {
        switch self {
        case .localNetwork: return "http://192.168.1.10:17890"
        case .tailscale: return "https://macbook.example.ts.net"
        case .customHTTPS: return "https://ccswitch.example.com"
        }
    }

    var connectButtonTitle: String {
        switch self {
        case .localNetwork: return "通过局域网连接"
        case .tailscale: return "通过 Tailscale 连接"
        case .customHTTPS: return "通过 HTTPS 连接"
        }
    }

    var requiresHTTPS: Bool {
        self != .localNetwork
    }

    var remotePanelTitle: String {
        switch self {
        case .localNetwork: return ""
        case .tailscale: return "首次连接可直接使用 Tailscale"
        case .customHTTPS: return "首次连接可直接使用 HTTPS"
        }
    }

    var remotePanelDetail: String {
        switch self {
        case .localNetwork: return ""
        case .tailscale:
            return "先在 Mac 上启用 Tailscale Serve，再扫描 Tailscale 模式生成的新二维码。"
        case .customHTTPS:
            return "先准备有效证书和安全转发入口，再扫描对应二维码或手动填写地址。"
        }
    }

    var setupButtonTitle: String {
        switch self {
        case .localNetwork: return ""
        case .tailscale: return "查看 Tailscale 设置步骤"
        case .customHTTPS: return "查看 HTTPS 设置步骤"
        }
    }
}

private struct PairingMethodButton: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let detail: String
    let symbol: String
    let badge: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            methodIcon
                            methodBadge
                            Spacer(minLength: 6)
                            chevron
                        }
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.ink)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .multilineTextAlignment(.leading)
                    }
                } else {
                    HStack(spacing: 13) {
                        methodIcon
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 7) {
                                Text(title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                                methodBadge
                            }
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(AppTheme.inkSecondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 6)
                        chevron
                    }
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(AppTheme.divider.opacity(0.78), lineWidth: 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityHint(detail)
    }

    private var methodIcon: some View {
        Image(systemName: symbol)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(AppTheme.accent)
            .frame(width: 44, height: 44)
            .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
    }

    private var methodBadge: some View {
        Text(badge)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(AppTheme.accentStrong)
            .padding(.horizontal, 7)
            .frame(minHeight: 20)
            .background(AppTheme.accent.opacity(0.09), in: Capsule())
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.inkSecondary)
    }
}

private struct PairingFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .font(.body)
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(AppTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(AppTheme.divider, lineWidth: 0.75)
            }
    }
}

struct HealthBadge: View {
    let health: HealthSnapshot
    let isPassive: Bool

    init(health: HealthSnapshot, isPassive: Bool = false) {
        self.health = health
        self.isPassive = isPassive
    }

    var body: some View {
        StatusBadge(
            text: isPassive ? localizedPassiveHealth(health.status) : localizedHealth(health.status),
            color: healthColor(health.status)
        )
    }
}

private struct HealthDetailsView: View {
    let health: HealthSnapshot
    let isPassive: Bool

    init(health: HealthSnapshot, isPassive: Bool = false) {
        self.health = health
        self.isPassive = isPassive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { primaryDetails }
                VStack(alignment: .leading, spacing: 6) { primaryDetails }
            }

            if let model = health.model, !model.isEmpty {
                Label("模型：\(model)", systemImage: "cpu")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let endpoint = health.endpoint, !endpoint.isEmpty {
                Label("端点：\(endpoint)", systemImage: "network")
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            if let error = health.error, !error.isEmpty {
                Label(
                    isPassive ? localizedPassiveHealthError(error) : localizedHealthError(error),
                    systemImage: "exclamationmark.triangle"
                )
                    .foregroundStyle(AppTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .foregroundStyle(AppTheme.inkSecondary)
    }

    @ViewBuilder
    private var primaryDetails: some View {
        if let latency = health.latencyMs {
            Label("\(latency) 毫秒", systemImage: "timer")
        }
        if let status = health.httpStatus {
            Label("HTTP \(status)", systemImage: "arrow.left.arrow.right")
        }
        if let retries = health.retryCount, retries > 0 {
            Label(
                isPassive ? "连续失败 \(retries) 次" : "重试 \(retries) 次",
                systemImage: "arrow.counterclockwise"
            )
        }
        if let lastCheck = health.lastCheck {
            Label(
                isPassive
                    ? formattedPassiveObservationText(
                        lastCheck,
                        hasFailures: passiveHealthIndicatesFailure(
                            health.status,
                            retryCount: health.retryCount
                        )
                    )
                    : formattedRemoteUpdateText(lastCheck),
                systemImage: "clock"
            )
        } else if health.latencyMs == nil, health.httpStatus == nil, health.retryCount == nil {
            Label(
                isPassive ? "尚无实际转发记录" : "尚未进行健康检查",
                systemImage: isPassive ? "arrow.up.arrow.down" : "waveform.path.ecg"
            )
        }
    }
}

private struct UsageSummaryView: View {
    let usage: UsageSnapshot
    let compact: Bool

    init(usage: UsageSnapshot, compact: Bool = false) {
        self.usage = usage
        self.compact = compact
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            if usage.state == "available" {
                if usage.items.isEmpty {
                    Text("额度已刷新，但供应商未返回可展示的项目")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.inkSecondary)
                } else {
                    ForEach(Array(usage.items.enumerated()), id: \.offset) { index, item in
                        usageItem(item, index: index)
                        if index < usage.items.count - 1 {
                            Divider().overlay(AppTheme.divider.opacity(0.8))
                        }
                    }
                }

                if let refresh = usage.lastRefresh {
                    Label(formattedRemoteUpdateText(refresh), systemImage: "clock")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.inkSecondary)
                }
            } else if usage.state == "unsupported" {
                Label("此供应商不支持额度查询", systemImage: "minus.circle")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.inkSecondary)
            } else if let error = usage.error, !error.isEmpty {
                Label(localizedUsageError(error), systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(AppTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("尚未刷新额度")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
        }
    }

    private func usageItem(_ item: UsageItem, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.planName?.nonEmpty ?? "额度 \(index + 1)")
                    .font((compact ? Font.caption : Font.subheadline).weight(.semibold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(usageAmount(item))
                    .font((compact ? Font.subheadline : Font.body).weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let progress = progressValue(item) {
                ProgressView(value: progress)
                    .tint(AppTheme.accent)
            }

            if let detail = usageDetail(item) {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let extra = item.extra?.nonEmpty, extra != usageAmount(item) {
                Text(extra)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func usageAmount(_ item: UsageItem) -> String {
        if let remaining = item.remaining {
            return "剩余 \(formatNumber(remaining)) \(item.unit ?? "")".trimmingCharacters(in: .whitespaces)
        }
        if let used = item.used, let total = item.total {
            return "已用 \(formatNumber(used)) / \(formatNumber(total)) \(item.unit ?? "")".trimmingCharacters(in: .whitespaces)
        }
        if let total = item.total {
            return "总额 \(formatNumber(total)) \(item.unit ?? "")".trimmingCharacters(in: .whitespaces)
        }
        if let used = item.used {
            return "已用 \(formatNumber(used)) \(item.unit ?? "")".trimmingCharacters(in: .whitespaces)
        }
        return item.extra?.nonEmpty ?? "额度已更新"
    }

    private func usageDetail(_ item: UsageItem) -> String? {
        guard item.remaining != nil else { return nil }
        if let used = item.used, let total = item.total {
            return "已用 \(formatNumber(used)) / 总额 \(formatNumber(total)) \(item.unit ?? "")"
                .trimmingCharacters(in: .whitespaces)
        }
        if let total = item.total {
            return "总额 \(formatNumber(total)) \(item.unit ?? "")"
                .trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private func progressValue(_ item: UsageItem) -> Double? {
        guard let total = item.total, total > 0 else { return nil }
        if let used = item.used {
            return min(max(used / total, 0), 1)
        }
        if let remaining = item.remaining {
            return min(max((total - remaining) / total, 0), 1)
        }
        return nil
    }

    private func formatNumber(_ value: Double) -> String {
        value.rounded() == value ? String(format: "%.0f", value) : String(format: "%.2f", value)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

private func localizedHealth(_ status: String) -> String {
    switch status.lowercased() {
    case "healthy", "ok", "available": return "正常"
    case "slow", "degraded": return "较慢"
    case "unavailable", "unhealthy", "failed", "error": return "异常"
    case "checking", "pending": return "检查中"
    case "unsupported": return "不支持"
    default: return "未检测"
    }
}

func localizedPassiveHealth(_ status: String) -> String {
    switch status.lowercased() {
    case "healthy", "ok", "available": return "上次转发成功"
    case "slow", "degraded": return "存在连续失败记录"
    case "unavailable", "unhealthy", "failed", "error": return "连续转发失败"
    default: return "暂无转发记录"
    }
}

func passiveHealthIndicatesFailure(_ status: String, retryCount: UInt32?) -> Bool {
    if let retryCount, retryCount > 0 { return true }
    switch status.lowercased() {
    case "slow", "degraded", "unavailable", "unhealthy", "failed", "error":
        return true
    default:
        return false
    }
}

func localizedHealthError(_ error: String) -> String {
    let value = error.lowercased()
    if value.contains("official providers do not expose")
        || value.contains("reachability-check target") {
        return "官方 OAuth 服务不支持独立健康检查，以实际请求状态为准。"
    }
    if value.contains("health check") && (value.contains("unsupported") || value.contains("not support")) {
        return "此供应商不支持独立健康检查，以实际请求状态为准。"
    }
    if value.contains("timeout") || value.contains("timed out") { return "健康检查超时，请重试" }
    if value.contains("429") || value.contains("too many requests") { return "请求过于频繁，请稍后重试" }
    if value.contains("401") || value.contains("403") || value.contains("unauthorized") {
        return "供应商认证失败，请在 Mac 上检查凭据"
    }
    if value.contains("network") || value.contains("connect") || value.contains("unavailable") {
        return "暂时无法连接供应商"
    }
    return "健康检查失败，请稍后重试"
}

func localizedPassiveHealthError(_ error: String) -> String {
    let value = error.lowercased()
    if value.contains("timeout") || value.contains("timed out") {
        return "失败原因：请求超时"
    }
    if value.contains("429") || value.contains("too many requests") {
        return "失败原因：供应商限流"
    }
    if value.contains("401") || value.contains("403") || value.contains("unauthorized") {
        return "失败原因：认证失败，请在 Mac 上检查凭据"
    }
    if value.contains("network")
        || value.contains("connect")
        || value.contains("connection")
        || value.contains("error sending request")
        || value.contains("dns")
        || value.contains("连接")
        || value.contains("域名解析")
        || value.contains("无法解析") {
        return "失败原因：未能建立上游连接"
    }
    if value.contains("上游") || value.contains("upstream") {
        return "失败原因：上游请求失败"
    }
    if value.contains("unavailable") {
        return "失败原因：供应商暂时不可用"
    }
    return "失败原因：请求未完成"
}

private func localizedUsageError(_ error: String) -> String {
    let value = error.lowercased()
    if value.contains("timeout") || value.contains("timed out") { return "额度刷新超时，请使用刷新按钮重试" }
    if value.contains("429") || value.contains("too many requests") {
        return "请求过于频繁，请稍后再刷新"
    }
    if value.contains("403") || value.contains("forbidden") {
        return "供应商拒绝了额度查询，请在 Mac 上检查账户权限"
    }
    if value.contains("401") || value.contains("unauthorized") {
        return "供应商认证已失效，请在 Mac 上更新凭据"
    }
    if value.contains("unavailable") || value.contains("network") || value.contains("connect") {
        return "额度服务暂时不可用，请稍后重试"
    }
    return "额度刷新失败，请使用刷新按钮重试"
}

private func localizedProviderType(_ type: String) -> String {
    let value = type.lowercased()
    if value == "custom" { return "自定义" }
    if value.contains("anthropic") { return "Anthropic API" }
    if value.contains("openai") { return "OpenAI 兼容 API" }
    if value.contains("gemini") || value.contains("google") { return "Google AI API" }
    if value.contains("oauth") { return "OAuth 授权" }
    if value.contains("official") { return "官方服务" }
    if value.contains("proxy") { return "代理服务" }
    if value.contains("subscription") { return "订阅服务" }
    return type.replacingOccurrences(of: "_", with: " ")
}

private func formattedRemoteTimestamp(_ value: String) -> String {
    guard let date = try? Date(value, strategy: .iso8601) else { return value }
    return date.formatted(date: .numeric, time: .shortened)
}

func formattedRemoteUpdateText(
    _ value: String,
    relativeTo referenceDate: Date = Date(),
    isCached: Bool = false
) -> String {
    guard let date = try? Date(value, strategy: .iso8601) else {
        return (isCached ? "上次更新于 " : "更新于 ") + value
    }
    return formattedUpdateText(date, relativeTo: referenceDate, isCached: isCached)
}

func formattedPassiveObservationText(
    _ value: String,
    relativeTo referenceDate: Date = Date(),
    hasFailures: Bool = false
) -> String {
    let prefix = hasFailures ? "最后失败：" : "最后成功："
    guard let date = try? Date(value, strategy: .iso8601) else {
        return prefix + value
    }
    if abs(date.timeIntervalSince(referenceDate)) < 60 {
        return prefix + "刚刚"
    }

    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.unitsStyle = .short
    return prefix + formatter.localizedString(for: date, relativeTo: referenceDate)
}

func formattedUpdateText(
    _ date: Date,
    relativeTo referenceDate: Date = Date(),
    isCached: Bool = false
) -> String {
    if abs(date.timeIntervalSince(referenceDate)) < 60 {
        return isCached ? "上次更新：刚刚" : "刚刚更新"
    }

    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.unitsStyle = .short
    let relative = formatter.localizedString(for: date, relativeTo: referenceDate)
    return (isCached ? "上次更新于 " : "更新于 ") + relative
}

private func healthColor(_ status: String) -> Color {
    switch status.lowercased() {
    case "healthy", "ok", "available": return AppTheme.success
    case "slow", "degraded", "checking", "pending": return AppTheme.warning
    case "unavailable", "unhealthy", "failed", "error": return AppTheme.danger
    default: return AppTheme.inkSecondary
    }
}
