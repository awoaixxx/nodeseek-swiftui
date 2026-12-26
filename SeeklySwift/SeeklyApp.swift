import SwiftUI
import BackgroundTasks

@main
struct SeeklyApp: App {
    @StateObject private var settings = AppSettings.shared
    @StateObject private var session = SessionStore.shared
    @StateObject private var local = LocalStore.shared
    init() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: NotifyService.taskID, using: nil) { task in
            if let t = task as? BGAppRefreshTask { NotifyService.handleBackground(t) }
        }
        NotifyService.scheduleBackground()
    }
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(session)
                .environmentObject(local)
                .preferredColorScheme(settings.colorScheme)
                .tint(settings.accent)
        }
    }
}

enum Tab: Int, CaseIterable { case home, history, search, messages, profile }

struct RootView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @State private var tab: Tab = .home
    /// Visited tabs stay alive (lazy keep-alive) so switching tabs
    /// no longer destroys the view tree / scroll position; tabs are
    /// only created on first visit, not all loaded at launch.
    @State private var visited: Set<Tab> = [.home]
    /// Pushed-page count per tab, saved/restored on switch so the
    /// bottom bar state matches the tab being shown.
    @State private var depthByTab: [Tab: Int] = [:]
    // Shared instance so hidesBottomBar() on pushed pages (other files)
    // drives the same controller this root view renders from.
    private let chrome = ScrollChromeController.shared
    @State private var unread = 0
    @Namespace private var bottomTabNS
    /// 专用于底栏胶囊平滑滑移的独立状态，与 tab 切换解耦，
    /// 彻底避免 withAnimation 穿透进 NavigationStack 导致整屏下移。
    @State private var indicatorTab: Tab = .home
    /// 按住底栏或横向拖动扫选时的液态透镜状态
    @State private var pressingTabBar = false
    @State private var hoveredTab: Tab? = nil
    @State private var checkInToast: String?
    @Environment(\.scenePhase) private var scenePhase

    /// 底栏距物理底边留白：全面屏 21（小白条上方 8），
    /// 非全面屏 12（1.1 贴底优化）。
    private var bottomBarBottomInset: CGFloat {
        AppSettings.bottomBarBottomInset
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // Lazy keep-alive: visited tabs remain in the hierarchy
            // (scroll position / navigation stack preserved), only
            // the active one is visible and hit-testable.
            ZStack {
                if visited.contains(.home) { tabPage(.home) { HomeView(chrome: chrome) } }
                if visited.contains(.history) { tabPage(.history) { HistoryView(chrome: chrome) } }
                if visited.contains(.search) { tabPage(.search) { SearchView(chrome: chrome) } }
                if visited.contains(.messages) { tabPage(.messages) { MessagesView(chrome: chrome) } }
                if visited.contains(.profile) { tabPage(.profile) { ProfileView() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom bar only on the five tab root pages: any pushed
            // page (hidesBottomBar) removes it with a fade/slide, and
            // popping back to the root restores it in its prior
            // expanded/shrunk state.
            // 底栏叶子视图单独监听 chrome：滚动改变 bottomOffset
            // 只重绘底栏，5 个 Tab 页面零重绘。
            RootBottomBarOverlay(
                chrome: chrome,
                bottomInset: bottomBarBottomInset,
                onDepthChange: { depthByTab[tab] = $0 }
            ) { _ in
                tabBar(fullWidth: max(58, UIScreen.main.bounds.width - 36))
            }
        }
        .background(SwipeBackEnabler())
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            // Keyboard up: pause chrome accumulation only. Never expand
            // a shrunk bottom bar (the keyboard covers it anyway, since
            // the root ignores the keyboard safe area).
            chrome.keyboardUp = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            chrome.keyboardUp = false
        }
        .overlay(alignment: .bottom) {
            if let checkInToast {
                Text(checkInToast).font(.footnote)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial).cornerRadius(20)
                    .padding(.bottom, bottomBarBottomInset + settings.bottomBarH + 25 - AppSettings.deviceSafeBottom)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: checkInToast)
        .task {
            await autoCheckIn()
        }
        .task(id: "\(scenePhase == .active)-\(session.currentID)-\(session.isLoggedIn)") {
            // 参考 iNod：仅在前台且已登录时运行 30 秒轮询；
            // 进前台立刻查一次，退后台或切号时 SwiftUI 自动取消任务。
            guard scenePhase == .active, session.isLoggedIn || session.currentUser != nil else {
                if !(session.isLoggedIn || session.currentUser != nil) { unread = 0 }
                return
            }
            let accountID = session.currentID
            while !Task.isCancelled {
                // 请求失败保留旧红点，不误清零、不广播。
                if let latest = await MessageRepository().unreadCountIfAvailable() {
                    guard !Task.isCancelled, session.currentID == accountID else { return }
                    let lotteryUnread = LotteryNotifyStore.shared.totalUnmutedUnread(settings: settings)
                    let total = latest + lotteryUnread
                    let changed = (total != unread)
                    unread = total
                    UserDefaults.standard.set(latest, forKey: "notify.lastUnread")
                    if changed {
                        NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
                    }
                }
                if settings.notifyLottery {
                    await LotteryNotifyStore.shared.checkDueLotteries(currentUser: session.currentUser)
                }
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await autoCheckIn() } }
        }
        .onChange(of: session.currentUser?.uid) { _, _ in
            Task { await autoCheckIn() }
        }
        .onChange(of: session.currentID) { _, _ in
            // 切号/退出登录后底栏未读徽标立即按新账号刷新，
            // 不残留上个账号的数字。
            Task { await refreshUnreadNow() }
        }
        .onChange(of: tab) { old, new in
            visited.insert(new)
            depthByTab[old] = chrome.pushedDepth
            chrome.reset()
            chrome.setPushedDepth(depthByTab[new] ?? 0)
            Task { await refreshUnreadNow() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .nsUnreadDidChange)) { _ in
            // 通知/私信标记已读后底栏「消息」红点立即同步。
            Task { await refreshUnreadNow() }
        }
    }

    @ViewBuilder
    private func tabPage<Content: View>(_ t: Tab,
                                        @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(tab == t ? 1 : 0)
            .allowsHitTesting(tab == t)
            .accessibilityHidden(tab != t)
            .zIndex(tab == t ? 1 : 0)
            // 隔断动画穿透：切 Tab 时页面本体不继承任何弹簧事务，
            // 导航栏与安全区不再被往下弹簧拉一下（1.7）。
            .transaction { $0.animation = nil }
    }

    /// 无动画切 Tab（页面秒切）+ 仅底栏胶囊平滑滑移。
    private func selectTab(_ t: Tab) {
        visited.insert(t)
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            tab = t
        }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            indicatorTab = t
        }
    }

    /// 立即刷新底栏未读红点；未登录清零，请求失败保留旧值。
    private func refreshUnreadNow() async {
        guard session.isLoggedIn || session.currentUser != nil else {
            unread = 0
            return
        }
        let accountID = session.currentID
        guard let latest = await MessageRepository().unreadCountIfAvailable(),
              !Task.isCancelled, session.currentID == accountID else { return }
        unread = latest + LotteryNotifyStore.shared.totalUnmutedUnread(settings: settings)
        UserDefaults.standard.set(latest, forKey: "notify.lastUnread")
    }

    private func autoCheckIn() async {
        guard session.isLoggedIn || session.currentUser != nil else { return }
        if let msg = await AutoCheckIn.runIfNeeded(uid: session.currentUser?.uid) {
            checkInToast = msg
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if checkInToast == msg { checkInToast = nil }
        }
    }

    /// Bottom shrink amount from the bottom bar's own offset
    /// (zhihu-minus-minus bottomOffset / bottomHideDistance), separate
    /// from the top bar's offset — no shared progress.
    private var chromeProgress: CGFloat { chrome.bottomProgress }

    private func tabBar(fullWidth: CGFloat) -> some View {
        let p: CGFloat = chromeProgress
        // 高度可调（我的 → 顶栏与底栏外观，52–80，默认 64）：
        // 展开高度跟随 settings.bottomBarH，收起后统一为 52x52
        // 正圆（与右侧刷新/排序/发帖圆形悬浮按钮对称），
        // 圆角 = 高度/2 自动成圆。
        let baseH: CGFloat = settings.bottomBarH
        let shrunkSize: CGFloat = 52
        let width: CGFloat = fullWidth + (shrunkSize - fullWidth) * p
        let height: CGFloat = baseH + (shrunkSize - baseH) * p
        let rowOpacity: Double = 1 - min(1, max(0, Double((p - 0.62) / 0.33)))
        let iconOpacity: Double = min(1, max(0, Double((p - 0.62) / 0.33)))
        return ZStack {
            tabRow(p: p, height: height).opacity(rowOpacity)
            tabIcon(tab, selected: true)
                .foregroundColor(settings.accent)
                .opacity(iconOpacity)
            if p > 0.85 {
                Button { chrome.expandBottomBar() } label: {
                    Color.clear.frame(width: width, height: height)
                        .contentShape(Capsule())
                }
            }
        }
        .frame(width: width, height: height)
        // Radius = half the height (zhihu-minus-minus bottom bar:
        // borderRadius 32 at the default height 64). Material is the system
        // regular liquid glass of its NativeTabs bar / GlassView
        // track, BlurView fallback intensity 130; no clipShape mask,
        // no shadow, no white sheen around the glass (that grouping
        // flattened it to a solid white capsule). See ChromeViews.
        .chromeGlassCapsule(radius: height / 2, fallbackIntensity: 130, slot: .bottom)
    }

    private func tabRow(p: CGFloat, height: CGFloat) -> some View {
        let tabs = Tab.allCases
        return GeometryReader { geo in
            let slotW = max(geo.size.width / CGFloat(tabs.count), 1)
            HStack(spacing: 0) {
                ForEach(tabs, id: \.rawValue) { t in
                    tabButton(t, p: p, height: height)
                }
            }
            // GeometryReader 默认 topLeading 对齐，tabButton 高
            // height-8 会让图标整体偏上 4pt；撑满并居中修复（1.8）。
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
            .contentShape(Rectangle())
            // 按住弹出液态放大透镜 + 横向拖动扫选、松手提交（1.7）。
            // simultaneous 与 tabButton 的 onTapGesture 并行：轻点走
            // onTap 的 selectTab，按住拖动走这里，松手提交同一目标，
            // selectTab 幂等不重复切换。缩回态（p>0.5）不响应扫选，
            // 仍由 tabBar 的整圆按钮点按展开。
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard p <= 0.5 else { return }
                        let idx = min(max(Int(value.location.x / slotW), 0),
                                      tabs.count - 1)
                        let target = tabs[idx]
                        if !pressingTabBar {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) {
                                pressingTabBar = true
                                hoveredTab = target
                                indicatorTab = target
                            }
                        } else if hoveredTab != target {
                            UISelectionFeedbackGenerator().selectionChanged()
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                                hoveredTab = target
                                indicatorTab = target
                            }
                        }
                    }
                    .onEnded { value in
                        guard p <= 0.5 else { return }
                        let idx = min(max(Int(value.location.x / slotW), 0),
                                      tabs.count - 1)
                        let finalTab = hoveredTab ?? tabs[idx]
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                            pressingTabBar = false
                            hoveredTab = nil
                        }
                        selectTab(finalTab)
                    }
            )
        }
        .frame(height: height)
        .padding(.horizontal, 8 * (1 - p))
    }

    private func tabButton(_ t: Tab, p: CGFloat, height: CGFloat) -> some View {
        let labelOpacity: Double = max(0, 1 - Double(p) * 2.2)
        let activeTab = hoveredTab ?? indicatorTab
        let isIndicatorHere = activeTab == t
        let isPressedLens = pressingTabBar && isIndicatorHere
        return VStack(spacing: 2) {
            tabIcon(t, selected: isIndicatorHere)
            Text(label(t))
                .font(.system(size: 11, weight: isIndicatorHere ? .semibold : .regular))
                .opacity(labelOpacity)
                .frame(height: 14 * (1 - p))
                .clipped()
        }
        .scaleEffect(isPressedLens ? 1.08 : 1.0)
        .frame(maxWidth: .infinity)
        .frame(height: height - 8)
        // 选中胶囊 matchedGeometry 平滑滑动；按住时换高透液态
        // 放大透镜并溢出底栏边缘（tabBar 容器不 clipped）；
        // 缩回时胶囊透明度随 p 淡出，小胶囊态不受影响。
        .background {
            if isIndicatorHere {
                ZStack {
                    if isPressedLens {
                        TabPressedGlassLens(radius: (height - 4) / 2)
                            .scaleEffect(x: 1.14, y: 1.24)
                    } else {
                        let isClarity = settings.themeID.usesClarityChrome
                        let pillAlpha = isClarity ? (scheme == .dark ? 0.22 : 0.14) : 0.24
                        Capsule()
                            .fill(settings.accent.opacity(pillAlpha * Double(1 - p)))
                    }
                }
                .matchedGeometryEffect(id: "bottomTabPill", in: bottomTabNS)
            }
        }
        .overlay(alignment: .topTrailing) { unreadBadge(for: t, opacity: labelOpacity) }
        .foregroundColor(isIndicatorHere ? settings.accent : .primary)
        .opacity(isIndicatorHere ? 1 : max(0, 1 - Double(p) * 1.6))
        .contentShape(Rectangle())
        .onTapGesture {
            if p > 0.5 {
                // Tapping the shrunk bar is the manual expand.
                chrome.expandBottomBar()
            } else {
                selectTab(t)
            }
        }
    }

    @ViewBuilder private func unreadBadge(for t: Tab, opacity: Double) -> some View {
        if t == .messages && unread > 0 {
            Text(unread > 99 ? "99+" : "\(unread)")
                .font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Color.red).clipShape(Capsule())
                .offset(x: -14, y: 2)
                .opacity(opacity)
        }
    }

    @ViewBuilder private func tabIcon(_ t: Tab, selected: Bool) -> some View {
        switch t {
        case .home: Image(systemName: selected ? "house.fill" : "house").font(.system(size: 21))
        case .history: Image(systemName: "clock.arrow.circlepath").font(.system(size: 21))
        case .search: Image(systemName: "magnifyingglass").font(.system(size: 21))
        case .messages: Image(systemName: selected ? "bell.fill" : "bell").font(.system(size: 21))
        case .profile:
            if let u = session.currentUser {
                AvatarView(uid: u.uid, pageURL: u.avatarURL, size: 26, name: u.name)
                    .overlay(Circle().stroke(settings.accent, lineWidth: selected ? 2 : 0))
            } else {
                Image(systemName: selected ? "person.fill" : "person").font(.system(size: 21))
            }
        }
    }
    private func label(_ t: Tab) -> String {
        switch t {
        case .home: return settings.t("首页"); case .history: return settings.t("历史")
        case .search: return settings.t("搜索"); case .messages: return settings.t("消息")
        case .profile: return settings.t("我的")
        }
    }
}

/// 底栏叶子覆盖层：唯一监听 chrome 的根级视图。滚动时只重绘
/// 底栏本身；pushedDepth 变化经回调同步回 RootView 的 per-tab 计数。
private struct RootBottomBarOverlay<Content: View>: View {
    @ObservedObject var chrome: ScrollChromeController
    let bottomInset: CGFloat
    let onDepthChange: (Int) -> Void
    let content: (_ progress: CGFloat) -> Content

    var body: some View {
        Group {
            if chrome.pushedDepth == 0 {
                // Full-height VStack + Spacer so ignoresSafeArea on the
                // greedy container truly extends to the physical bottom
                // edge; on the fixed-height tabBar alone it was a no-op
                // and the bar sat at safeArea(34) + inset(21) = 55pt.
                // Spacer does not intercept touches above the bar.
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    content(chrome.bottomProgress)
                        .padding(.leading, 18 - 2 * chrome.bottomProgress)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, bottomInset)
                }
                .ignoresSafeArea(.container, edges: .bottom)
                // Slide only, no opacity: alpha on an ancestor of the
                // glass breaks its backdrop sampling (zhihu glass
                // mode hides by translation only).
                .transition(.move(edge: .bottom))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: chrome.pushedDepth)
        .onChange(of: chrome.pushedDepth) { _, depth in
            onDepthChange(depth)
        }
    }
}
