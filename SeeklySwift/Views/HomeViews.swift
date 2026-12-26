import SwiftUI
import UIKit

/// 首页刷新结果提示胶囊（顶栏下方主题色胶囊，1 秒自动收起）。
struct RefreshBanner: Equatable {
    let id = UUID()
    let text: String
}

/// 单个板块的独立列表状态：左右滑动时相邻页面同时保留各自
/// 内容，已访板块秒切、未访板块骨架屏（1.6）。
struct CategoryFeedState {
    var posts: [PostSummary] = []
    var pinned: [PostSummary] = []
    var loading = false
    var refreshing = false
    var error: String? = nil
    var page = 1
    var ended = false
    var loadedSort: SortMode? = nil
    var loadedOnce = false
}

@MainActor
final class HomeViewModel: ObservableObject {
    @Published var feeds: [Category: CategoryFeedState] = [:]
    @Published var category: Category = .all
    @Published var sort: SortMode = .newPost
    @Published var refreshBanner: RefreshBanner?

    private let repo = PostRepository()
    /// 每板块在途任务与代次号：reset 先取消旧任务，回写前校验
    /// token，旧请求晚到也不能覆盖该板块新列表。
    private var loadTasks: [Category: Task<Bool, Never>] = [:]
    private var loadTokens: [Category: Int] = [:]
    /// 切号代次：切号后整表缓存失效，旧账号请求晚到不回写。
    private var generation = 0
    private var bannerTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?

    func state(for cat: Category) -> CategoryFeedState {
        feeds[cat] ?? CategoryFeedState()
    }

    /// 切号/退出：取消全部在途请求并清空各板块缓存。
    func invalidateAll() {
        generation += 1
        prefetchTask?.cancel()
        prefetchTask = nil
        for task in loadTasks.values { task.cancel() }
        loadTasks.removeAll()
        feeds.removeAll()
        refreshBanner = nil
    }

    /// 滑入某板块时按需加载：已加载且排序一致直接复用缓存。
    func loadIfNeeded(category cat: Category) async {
        let s = state(for: cat)
        if s.loadedOnce && s.loadedSort == sort && !s.posts.isEmpty { return }
        if s.loading && s.loadedSort == sort { return }
        // 静默预热在途：不重复请求，等它写回缓存即可上屏。
        if loadTasks[cat] != nil && s.loadedSort == sort { return }
        await load(category: cat, reset: true)
    }

    @discardableResult
    /// silent：后台预热相邻板块，不置 loading（不显骨架屏）、
    /// 不阻塞预热头像；isRefresh：下拉刷新，开始/结束各一次
    /// 合并写 feeds（refreshing+loading 同步置位）。
    func load(category cat: Category? = nil, reset: Bool = true,
              targetPage: Int? = nil, silent: Bool = false,
              isRefresh: Bool = false) async -> Bool {
        let targetCat = cat ?? category
        var cur = state(for: targetCat)
        if reset {
            loadTasks[targetCat]?.cancel()
        } else if cur.loading {
            return false
        }
        let nextToken = (loadTokens[targetCat] ?? 0) + 1
        loadTokens[targetCat] = nextToken
        let gen = generation
        if reset { cur.page = 1; cur.ended = false }
        let requestPage = reset ? 1 : (targetPage ?? cur.page)
        let requestSort = sort
        // 冷启动与前台刷新/切排序均有界预热首屏头像（同帧同出）；
        // 冷启动预算更长，刷新预算较短（1.6 头像滞后优化文档）。
        let isColdLoad = reset && !cur.loadedOnce && cur.posts.isEmpty && !silent
        if !silent {
            cur.loading = true
            if isRefresh { cur.refreshing = true }
        }
        // 静默预热也写 loadedSort，供 loadIfNeeded 识别在途预热
        // 不重复请求；但不置 loading，不显骨架屏。
        cur.loadedSort = requestSort
        feeds[targetCat] = cur

        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            do {
                let result = try await self.repo.homeList(
                    category: targetCat, sort: requestSort, page: requestPage)
                guard self.generation == gen,
                      self.loadTokens[targetCat] == nextToken,
                      !Task.isCancelled else { return false }
                // 静默预热期间排序已变：丢弃旧排序结果，不写缓存。
                if silent && self.sort != requestSort { return false }

                let list = result.posts
                let firstScreen = (result.pinned + Array(list.prefix(16))).map {
                    (uid: $0.authorUID, pageURL: $0.avatarURL)
                }
                if !silent {
                    if reset {
                        // 冷启动、下拉刷新、悬浮刷新、切排序统一预热
                        // 首屏前 16 条：命中内存/磁盘毫秒级返回；4G
                        // 弱网下有新头像时最多等待 0.65s/0.90s，让
                        // 帖子文字与头像尽量同帧上屏。
                        let budget: TimeInterval = isColdLoad ? 0.90 : 0.65
                        await ImageLoader.shared.warmUpAvatars(firstScreen, timeout: budget)
                    } else if !list.isEmpty {
                        // 翻页新数据上屏前轻量预热前 10 条（上限
                        // 0.25s），减少底部加载闪占位。
                        let pageHead = list.prefix(10).map {
                            (uid: $0.authorUID, pageURL: $0.avatarURL)
                        }
                        await ImageLoader.shared.warmUpAvatars(pageHead, timeout: 0.25)
                    }
                    guard self.generation == gen,
                          self.loadTokens[targetCat] == nextToken,
                          !Task.isCancelled else { return false }
                }

                var st = self.state(for: targetCat)
                if reset {
                    st.posts = list
                    st.pinned = result.pinned
                    st.page = 1
                    st.ended = false
                } else {
                    let ids = Set(st.posts.map(\.id))
                    st.posts += list.filter { !ids.contains($0.id) }
                }
                if list.isEmpty { st.ended = true }
                st.error = nil
                st.loading = false
                st.refreshing = false
                st.loadedOnce = true
                st.loadedSort = requestSort
                self.feeds[targetCat] = st

                // 顺带同步历史记录同 ID 帖子的最新标题/计数
                // （原地更新，不改变浏览顺序）。
                LocalStore.shared.syncHistory(from: result.pinned + list)

                // 后台补齐本页剩余帖子头像（静默预热相邻板块时
                // 连同首屏一起预取，均不阻塞上屏）。
                let bgBatch: [(uid: Int?, pageURL: String?)]
                if silent {
                    bgBatch = (result.pinned + list).map {
                        (uid: $0.authorUID, pageURL: $0.avatarURL)
                    }
                } else if reset {
                    bgBatch = list.dropFirst(16).map {
                        (uid: $0.authorUID, pageURL: $0.avatarURL)
                    }
                } else {
                    bgBatch = list.dropFirst(10).map {
                        (uid: $0.authorUID, pageURL: $0.avatarURL)
                    }
                }
                if !bgBatch.isEmpty {
                    Task { await ImageLoader.shared.prefetchAvatars(bgBatch) }
                }
                if reset && !silent && !list.isEmpty {
                    Task { await LotteryNotifyStore.shared.scanRecentPosts(list) }
                }
                return true
            } catch {
                guard self.generation == gen,
                      self.loadTokens[targetCat] == nextToken,
                      !Task.isCancelled else { return false }
                var st = self.state(for: targetCat)
                if silent {
                    // 预热失败不留错误态，滑入时正常加载重试。
                    st.loading = false
                    st.refreshing = false
                    self.feeds[targetCat] = st
                    return false
                }
                st.error = error.localizedDescription
                st.loading = false
                st.refreshing = false
                self.feeds[targetCat] = st
                return false
            }
        }
        loadTasks[targetCat] = task
        let ok = await task.value
        if loadTokens[targetCat] == nextToken { loadTasks[targetCat] = nil }
        return ok
    }

    /// 下拉刷新/刷新按钮共用：只刷该板块，成功后对比帖子 id
    /// 弹结果胶囊；失败/已切走不误弹，失败保留旧列表。
    func refresh(category cat: Category? = nil) async {
        let targetCat = cat ?? category
        let cur = state(for: targetCat)
        guard !cur.refreshing else { return }
        let oldIDs = Set(cur.posts.map(\.id))
        let hadPosts = !cur.posts.isEmpty
        // refreshing/loading 由 load(isRefresh:) 开始与结束各
        // 合并写一次，不再单独写 feeds。
        let ok = await load(category: targetCat, reset: true, isRefresh: true)
        let after = state(for: targetCat)
        guard ok, targetCat == category else { return }
        let newCount = hadPosts
            ? after.posts.reduce(0) { $0 + (oldIDs.contains($1.id) ? 0 : 1) }
            : after.posts.count
        showRefreshBanner(newCount > 0 ? "更新了 \(newCount) 条帖子" : "已是最新")
    }

    private func showRefreshBanner(_ text: String) {
        bannerTask?.cancel()
        let banner = RefreshBanner(text: text)
        refreshBanner = banner
        bannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self,
                  self.refreshBanner?.id == banner.id else { return }
            self.refreshBanner = nil
        }
    }

    /// 滚动前置预取：当前行进入视口时，提前把其后 12 行未命中
    /// 内存的头像送入独立头像通道，避免快速滑动时滚到眼前才
    /// 开始下载（1.6 头像滞后优化文档）。
    func prefetchAvatarsAhead(category cat: Category, current: PostSummary) {
        let posts = state(for: cat).posts
        guard let idx = posts.firstIndex(of: current) else { return }
        let start = idx + 1
        guard start < posts.count else { return }
        let end = min(posts.count, start + 12)
        let upcoming = posts[start..<end].compactMap { post -> (uid: Int?, pageURL: String?)? in
            if ImageLoader.shared.cachedAvatarSync(uid: post.authorUID, pageURL: post.avatarURL) != nil {
                return nil
            }
            return (uid: post.authorUID, pageURL: post.avatarURL)
        }
        guard !upcoming.isEmpty else { return }
        Task { await ImageLoader.shared.prefetchAvatars(upcoming) }
    }

    func loadMoreIfNeeded(category cat: Category, current: PostSummary) async {
        let st = state(for: cat)
        guard !st.ended, !st.loading,
              let idx = st.posts.firstIndex(of: current),
              idx >= st.posts.count - 5 else { return }
        // 先算目标页、成功后才推进 page：失败不跳页。
        let nextPage = st.page + 1
        if await load(category: cat, reset: false, targetPage: nextPage) {
            var updated = state(for: cat)
            updated.page = nextPage
            feeds[cat] = updated
        }
    }

    /// 列表被关键词过滤后可见条数不足时，主动补拉下一页。
    /// 失败不推进 page（哨兵 task id 不变，不会死循环重试）；
    /// 拉到空页由 load 置 ended，补页自然停止。
    func loadNextPageIfNeeded(category cat: Category) async {
        let st = state(for: cat)
        guard !st.ended, !st.loading, st.error == nil else { return }
        let nextPage = st.page + 1
        if await load(category: cat, reset: false, targetPage: nextPage) {
            var updated = state(for: cat)
            updated.page = nextPage
            feeds[cat] = updated
        }
    }

    /// 当前板块加载完成后延迟 0.4s 静默预热相邻 1 个未加载
    /// （或排序已过期）板块，滑过去直接秒出、不看骨架屏。
    /// 不抢首屏带宽；切号/切排序/快速滑动时旧预热自动失效。
    func scheduleAdjacentPrefetch(around current: Category,
                                  visible: [Category]) {
        prefetchTask?.cancel()
        guard state(for: current).loadedOnce,
              let idx = visible.firstIndex(of: current) else { return }
        let candidates = [idx + 1, idx - 1]
            .filter { visible.indices.contains($0) }
            .map { visible[$0] }
        guard let nextCat = candidates.first(where: { cat in
            let s = state(for: cat)
            return (!s.loadedOnce || s.loadedSort != sort)
                && !s.loading && loadTasks[cat] == nil
        }) else { return }
        let expectedGen = generation
        let expectedSort = sort
        prefetchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self,
                  self.generation == expectedGen,
                  self.sort == expectedSort,
                  self.category == current else { return }
            let s = self.state(for: nextCat)
            guard (!s.loadedOnce || s.loadedSort != self.sort),
                  !s.loading, self.loadTasks[nextCat] == nil else { return }
            _ = await self.load(category: nextCat, reset: true, silent: true)
        }
    }
}

struct HomeView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var local: LocalStore
    @EnvironmentObject var session: SessionStore
    @StateObject private var vm = HomeViewModel()
    let chrome: ScrollChromeController
    @Namespace private var categoryNS
    @State private var showEditor = false
    @State private var target: PostListTarget?
    @State private var showSortLabel = false
    @State private var sortLabelToken = 0
    @State private var scrollTopTick = 0
    @State private var fabExpanded = false

    private var homeCanvasColor: Color {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        if settings.feedTemplate == .zhihu && !settings.hasCustomPageBackground && theme.id == .liquid {
            return theme.isDark
                ? Color(red: 0.071, green: 0.071, blue: 0.071)
                : Color(red: 0.965, green: 0.965, blue: 0.965)
        }
        if (settings.feedTemplate == .modernCard || settings.feedTemplate == .softCard)
            && theme.id == .liquid && !settings.hasCustomPageBackground {
            return theme.separatorColor
        }
        return theme.pageBackground
    }

    var body: some View {
        let curState = vm.state(for: vm.category)
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                // 板块左右滑动分页：每页独立缓存/滚动，点顶栏
                // 同样驱动 selection 平滑滑动（1.6）。
                TabView(selection: Binding(
                    get: { vm.category },
                    set: { newCat in
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            vm.category = newCat
                        }
                    }
                )) {
                    ForEach(settings.visibleCategories) { cat in
                        CategoryFeedPage(
                            category: cat,
                            vm: vm,
                            chrome: chrome,
                            scrollTopTick: vm.category == cat ? scrollTopTick : 0,
                            onOpen: { post in
                                target = .post(post)
                                local.recordView(post)
                            }
                        )
                        .tag(cat)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea(.container, edges: .bottom)

                if fabExpanded {
                    Color.clear
                        .contentShape(Rectangle())
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                fabExpanded = false
                            }
                        }
                        .zIndex(1)
                }

                floatingButtons(refreshing: curState.refreshing)
                    .zIndex(2)
            }
            .background(homeCanvasColor.ignoresSafeArea())
            .overlay(alignment: .top) {
                let theme = settings.resolvedTheme(dark: scheme == .dark)
                ZStack(alignment: .top) {
                    if !theme.id.usesClarityChrome {
                        // 顶部柔光羽化遮罩：按真实顶部安全区 + 顶栏高度 + 38pt 羽化区计算，
                        // 完整覆盖状态栏与胶囊底部，让滚动内容平滑隐入后方，绝不硬截断。
                        let safeTop = AppSettings.deviceSafeTop
                        let scrimH = safeTop + settings.topBarH + 38
                        LinearGradient(
                            stops: [
                                .init(color: homeCanvasColor, location: 0.0),
                                .init(color: homeCanvasColor.opacity(0.95), location: Double((safeTop + 8) / max(scrimH, 1))),
                                .init(color: homeCanvasColor.opacity(0.72), location: Double((safeTop + settings.topBarH + 6) / max(scrimH, 1))),
                                .init(color: homeCanvasColor.opacity(0.0), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: scrimH)
                        .frame(maxWidth: .infinity)
                        .ignoresSafeArea(edges: .top)
                        .allowsHitTesting(false)
                    }

                    if theme.id.usesClarityChrome {
                        ClarityTopHeader(
                            vm: vm,
                            chrome: chrome,
                            canvasColor: homeCanvasColor,
                            categoryNS: categoryNS,
                            onNewPost: { showEditor = true },
                            onScrollTop: { scrollTopTick += 1 }
                        )
                    } else {
                        categoryBar
                    }

                    Group {
                        if let banner = vm.refreshBanner {
                            Text(banner.text)
                                .font(settings.font(13, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(settings.accent, in: Capsule())
                                .shadow(color: settings.accent.opacity(0.22), radius: 6, y: 2)
                                .padding(.top, theme.id == .clarity ? 82 : (theme.id.usesClarityChrome ? 92 : settings.topBarH + 18))
                                .transition(.move(edge: .top).combined(with: .opacity))
                                .allowsHitTesting(false)
                        }
                    }
                    // 动画仅作用于刷新胶囊，不包裹顶栏，
                    // 避免动画组破坏顶栏液态玻璃折射（1.5）
                    .animation(.spring(response: 0.3, dampingFraction: 0.85),
                               value: vm.refreshBanner)
                }
            }
            .navigationBarHidden(true)
            .postListDestination($target)
            .sheet(isPresented: $showEditor) {
                EditorSheet(mode: .newPost) {
                    Task { await vm.load(category: vm.category, reset: true) }
                }
            }
            .task {
                vm.sort = SortMode(rawValue: settings.sortRaw) ?? .newPost
                await vm.loadIfNeeded(category: vm.category)
                vm.scheduleAdjacentPrefetch(around: vm.category,
                                            visible: settings.visibleCategories)
            }
            .onChange(of: vm.category) { _, newCat in
                fabExpanded = false
                chrome.expand()
                Task {
                    await vm.loadIfNeeded(category: newCat)
                    vm.scheduleAdjacentPrefetch(around: newCat,
                                                visible: settings.visibleCategories)
                }
            }
            // 切号/退出：各板块缓存整表失效并按新账号重拉当前板块。
            .onChange(of: session.currentID) { _, _ in
                vm.invalidateAll()
                Task { await vm.loadIfNeeded(category: vm.category) }
            }
            // 当前选中板块被隐藏后自动切回第一个可见板块，
            // 不停留在已隐藏板块上。
            .onChange(of: settings.visibleCategories) { _, visible in
                if !visible.contains(vm.category), let first = visible.first {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                        vm.category = first
                    }
                    Task { await vm.loadIfNeeded(category: first) }
                }
            }
        }
    }

    /// 右下角悬浮按钮（全主题统一）：默认单颗圆形按钮，轻点刷新（刷新关闭时则切换展开），
    /// 长按展开「发帖」「排序」操作菜单；点空白处或再点收起图标自动折叠。
    @ViewBuilder
    private func floatingButtons(refreshing: Bool) -> some View {
        let isClarity = settings.themeID.usesClarityChrome
        let btnSize: CGFloat = isClarity ? 48 : 52
        let btnRadius: CGFloat = btnSize / 2
        let hasRefresh = settings.showRefreshButton
        let hasSort = settings.showSortButton
        let hasNewPost = settings.showNewPostButton
        let hasExpandable = hasSort || hasNewPost

        if hasRefresh || hasExpandable {
            VStack(alignment: .trailing, spacing: isClarity ? 10 : 12) {
                if fabExpanded && hasExpandable {
                    if hasNewPost {
                        Button { openEditorFromFAB() } label: {
                            HStack(spacing: 8) {
                                Text("发帖")
                                    .font(.system(size: 13, weight: .medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .glassCapsule(radius: 16)

                                Image(systemName: "square.and.pencil")
                                    .font(.system(size: isClarity ? 17 : 18, weight: .medium))
                                    .frame(width: btnSize, height: btnSize)
                                    .glassCapsule(radius: btnRadius)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("发新帖")
                        .transition(.move(edge: .bottom).combined(with: .scale(scale: 0.82, anchor: .bottomTrailing)))
                    }

                    if hasSort {
                        Button { toggleSortFromFAB() } label: {
                            HStack(spacing: 8) {
                                Text("排序 · \(vm.sort.rawValue)")
                                    .font(.system(size: 13, weight: .medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .glassCapsule(radius: 16)

                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: isClarity ? 16 : 17, weight: .medium))
                                    .frame(width: btnSize, height: btnSize)
                                    .glassCapsule(radius: btnRadius)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换排序，当前为\(vm.sort.rawValue)")
                        .transition(.move(edge: .bottom).combined(with: .scale(scale: 0.82, anchor: .bottomTrailing)))
                    }
                }

                HStack(spacing: 8) {
                    if showSortLabel && !fabExpanded {
                        Text(vm.sort.rawValue)
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .glassCapsule(radius: 18)
                            .transition(.move(edge: .trailing).combined(with: .scale(scale: 0.88, anchor: .trailing)))
                    }

                    Group {
                        if fabExpanded {
                            Image(systemName: "xmark")
                                .font(.system(size: isClarity ? 16 : 17, weight: .semibold))
                        } else if hasRefresh {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: isClarity ? 16 : 17, weight: .medium))
                                .rotationEffect(.degrees(refreshing ? 360 : 0))
                                .animation(refreshing
                                           ? .linear(duration: 0.8).repeatForever(autoreverses: false)
                                           : .default,
                                           value: refreshing)
                        } else {
                            Image(systemName: "ellipsis")
                                .font(.system(size: isClarity ? 17 : 18, weight: .medium))
                        }
                    }
                    .frame(width: btnSize, height: btnSize)
                    .contentShape(Circle())
                    .glassCapsule(radius: btnRadius)
                    .onTapGesture {
                        if fabExpanded {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                fabExpanded = false
                            }
                        } else if hasRefresh {
                            guard !refreshing else { return }
                            chrome.expand()
                            scrollTopTick += 1
                            Task { await vm.refresh(category: vm.category) }
                        } else if hasExpandable {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                                fabExpanded = true
                            }
                        }
                    }
                    .onLongPressGesture(minimumDuration: 0.32) {
                        guard hasExpandable else { return }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                            fabExpanded.toggle()
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(fabExpanded ? "收起操作菜单" : (hasRefresh ? "刷新，长按展开更多操作" : "展开操作菜单"))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(named: hasExpandable ? "展开更多操作" : "刷新") {
                        if hasExpandable {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                                fabExpanded.toggle()
                            }
                        } else if hasRefresh && !refreshing {
                            chrome.expand()
                            scrollTopTick += 1
                            Task { await vm.refresh(category: vm.category) }
                        }
                    }
                }
            }
            .foregroundColor(.primary)
            .padding(.trailing, isClarity ? 14 : 16)
            .floatingBottomChromePadding(chrome, base: 104 - AppSettings.bottomBarDownShift)
        }
    }

    private func openEditorFromFAB() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
            fabExpanded = false
        }
        showEditor = true
    }

    private func toggleSortFromFAB() {
        vm.sort = vm.sort == .newPost ? .newComment : .newPost
        settings.sortRaw = vm.sort.rawValue
        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
            fabExpanded = false
        }
        sortLabelToken += 1
        let token = sortLabelToken
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            showSortLabel = true
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if sortLabelToken == token {
                withAnimation(.easeOut(duration: 0.25)) {
                    showSortLabel = false
                }
            }
        }
        // 当前板块立即按新排序重拉，其余板块滑过去时
        // 因 loadedSort != sort 自动刷新。
        Task {
            await vm.load(category: vm.category, reset: true)
            vm.scheduleAdjacentPrefetch(
                around: vm.category,
                visible: settings.visibleCategories)
        }
    }

    private var categoryBar: some View {
        // 高度可调（我的 → 顶栏与底栏外观，36–60，默认 46）：
        // 胶囊圆角 = 高度/2，选中 pill 上下内边距随高度联动。
        let barH = settings.topBarH
        let pillVPad = max(4, min(10, (barH - 28) / 2))
        return HStack(spacing: 10) {
            // 外层普通 ZStack 承接液态玻璃，ScrollView 只做胶囊裁切；
            // 玻璃直接挂 UIScrollView 会被其独立图层压平（1.5）
            ZStack {
                ScrollViewReader { barProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 3) {
                            ForEach(settings.visibleCategories) { c in
                                Button {
                                    withAnimation(.spring(response: 0.30,
                                                          dampingFraction: 0.82)) {
                                        vm.category = c
                                    }
                                    chrome.expand()
                                } label: {
                                    Text(c.rawValue)
                                        .font(settings.font(14.5, weight: vm.category == c ? .semibold : .regular))
                                        .foregroundColor(vm.category == c ? settings.accent : .primary.opacity(0.82))
                                        .padding(.horizontal, 13.5)
                                        .padding(.vertical, pillVPad)
                                        .background {
                                            if vm.category == c {
                                                Capsule()
                                                    .fill(settings.accent.opacity(0.14))
                                                    .matchedGeometryEffect(
                                                        id: "categoryPill",
                                                        in: categoryNS)
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                                .id(c)
                            }
                        }
                        .padding(.horizontal, 6)
                    }
                    .clipShape(Capsule())
                    // 选中板块自动滚入顶栏居中（点选/左右滑都走这里）
                    .onChange(of: vm.category) { _, newCat in
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            barProxy.scrollTo(newCat, anchor: .center)
                        }
                    }
                }
            }
            .frame(height: barH)
            .chromeGlassCapsule(radius: barH / 2, fallbackIntensity: 100, slot: .top)
        }
        .padding(.horizontal, 16).padding(.top, 8)
        // 只靠位移隐藏，绝不套 .opacity（1.5 修复）；位移由
        // 局部修饰器监听 chrome，不重绘 HomeView。
        .topChromeOffset(chrome)
    }
}

/// 清朗主题专属顶栏：
/// - 素净通栏（clarity）顶部态：居中「NodeSeek」标题（无左右按钮），下方纯平分类条 + 底部主题色短下划线 + 细分割线
/// - 柔卡清朗（cleanCard）顶部态：左「新帖子/新评论」排序胶囊 + 中「NodeSeek」标题 + 右「+」发帖圆钮 + 下划线分类条
/// - 滚动收起态：只保留悬浮磨砂分类胶囊，选中项以柔和浅色胶囊高亮（若关闭「自动缩回」则常驻顶部完整栏）
private struct ClarityTopHeader: View {
    @ObservedObject var vm: HomeViewModel
    let chrome: ScrollChromeController
    let canvasColor: Color
    let categoryNS: Namespace.ID
    let onNewPost: () -> Void
    let onScrollTop: () -> Void

    @ObservedObject private var topState = ScrollChromeController.shared.topState
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var settings: AppSettings

    private var showFullHeader: Bool {
        !settings.topBarAutoHide || topState.isAtTop
    }

    var body: some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        if showFullHeader {
            fullHeader(theme: theme)
                .transition(.opacity)
        } else {
            floatingCategoryCapsule(theme: theme)
                .transition(.opacity)
        }
    }

    private func fullHeader(theme: AppTheme) -> some View {
        let headerBg: Color = theme.id == .clarity ? theme.surfaceBackground : canvasColor
        let isPlainClarity = theme.id == .clarity
        return VStack(spacing: 0) {
            // 导航栏：素净通栏仅保留居中标题，柔卡清朗保留左右排序/发帖按钮
            ZStack {
                Text("NodeSeek")
                    .font(.system(size: 17.5, weight: .bold))
                    .foregroundColor(.primary)
                    .contentShape(Rectangle())
                    .onTapGesture { onScrollTop() }

                if !isPlainClarity {
                    HStack {
                        Button {
                            vm.sort = vm.sort == .newPost ? .newComment : .newPost
                            settings.sortRaw = vm.sort.rawValue
                            Task {
                                await vm.load(category: vm.category, reset: true)
                                vm.scheduleAdjacentPrefetch(
                                    around: vm.category,
                                    visible: settings.visibleCategories)
                            }
                        } label: {
                            Text(vm.sort.rawValue)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundColor(.primary)
                                .padding(.horizontal, 15)
                                .frame(height: 36)
                        }
                        .buttonStyle(.plain)
                        .glassCapsule(radius: 18)
                        .accessibilityLabel("切换排序，当前为\(vm.sort.rawValue)")

                        Spacer()

                        Button { onNewPost() } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 18, weight: .regular))
                                .foregroundColor(.primary)
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .glassCapsule(radius: 18)
                        .accessibilityLabel("发新帖")
                    }
                }
            }
            .frame(height: isPlainClarity ? 34 : 44)
            .padding(.horizontal, 16)
            .padding(.top, 2)

            // 分类标签条：纯平无胶囊底色，选中项粗体主色 + 短圆角下划线
            ScrollViewReader { barProxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 22) {
                        ForEach(settings.visibleCategories) { c in
                            let selected = vm.category == c
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                    vm.category = c
                                }
                                chrome.expand()
                            } label: {
                                VStack(spacing: 6) {
                                    Text(c.rawValue)
                                        .font(settings.font(15.5, weight: selected ? .semibold : .regular))
                                        .foregroundColor(selected ? .primary : .secondary)
                                        .fixedSize()

                                    ZStack {
                                        Capsule()
                                            .fill(Color.clear)
                                            .frame(width: 24, height: 2.5)
                                        if selected {
                                            Capsule()
                                                .fill(theme.accent)
                                                .frame(width: 24, height: 2.5)
                                                .matchedGeometryEffect(
                                                    id: "clarityUnderline",
                                                    in: categoryNS
                                                )
                                        }
                                    }
                                }
                                .padding(.top, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(c)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .onChange(of: vm.category) { _, newCat in
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                        barProxy.scrollTo(newCat, anchor: .center)
                    }
                }
            }
            .frame(height: 40)

            Divider()
                .overlay(theme.dividerColor)
        }
        .background(headerBg.ignoresSafeArea(edges: .top))
    }

    private func floatingCategoryCapsule(theme: AppTheme) -> some View {
        let safeTop = AppSettings.deviceSafeTop
        let scrimH = safeTop + 56
        let barH: CGFloat = 44
        return ZStack(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: canvasColor.opacity(0.92), location: 0.0),
                    .init(color: canvasColor.opacity(0.55), location: Double((safeTop + 12) / max(scrimH, 1))),
                    .init(color: canvasColor.opacity(0.0), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: scrimH)
            .frame(maxWidth: .infinity)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)

            ZStack {
                ScrollViewReader { barProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(settings.visibleCategories) { c in
                                let selected = vm.category == c
                                Button {
                                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                        vm.category = c
                                    }
                                } label: {
                                    Text(c.rawValue)
                                        .font(settings.font(14.5, weight: selected ? .semibold : .regular))
                                        .foregroundColor(selected ? theme.accent : .primary.opacity(0.84))
                                        .padding(.horizontal, 13.5)
                                        .padding(.vertical, 7)
                                        .background {
                                            if selected {
                                                Capsule()
                                                    .fill(theme.accent.opacity(theme.isDark ? 0.24 : 0.14))
                                                    .matchedGeometryEffect(
                                                        id: "clarityFloatPill",
                                                        in: categoryNS
                                                    )
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                                .id(c)
                            }
                        }
                        .padding(.horizontal, 5)
                    }
                    .clipShape(Capsule())
                    .onChange(of: vm.category) { _, newCat in
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            barProxy.scrollTo(newCat, anchor: .center)
                        }
                    }
                }
            }
            .frame(height: barH)
            .chromeGlassCapsule(radius: barH / 2, fallbackIntensity: 100, slot: .top)
            .padding(.horizontal, 14)
            .padding(.top, 6)
        }
    }
}

/// 单个板块的帖子列表页：独立滚动/下拉刷新/顶底栏追踪，
/// 未加载时骨架屏，已加载秒切保留数据与滚动位置（1.6）。
private struct CategoryFeedPage: View {
    let category: Category
    @ObservedObject var vm: HomeViewModel
    let chrome: ScrollChromeController
    let scrollTopTick: Int
    let onOpen: (PostSummary) -> Void
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var local: LocalStore

    var body: some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        let st = vm.state(for: category)
        // 视图层实时过滤：不破坏底层缓存，增删关键词立即生效，
        // 删词后被隐藏帖子无需重新请求即可恢复。
        let keywords = settings.blockedKeywords
        let visiblePinned = st.pinned.filter {
            !settings.isPostBlocked($0, isPinned: true, cachedKeywords: keywords)
        }
        let visiblePosts = st.posts.filter {
            !settings.isPostBlocked($0, cachedKeywords: keywords)
        }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    let topSpacerH: CGFloat = theme.id == .clarity
                        ? 76
                        : (theme.id.usesClarityChrome ? 92 : (settings.topBarH + 32))
                    Color.clear.frame(height: topSpacerH).id("home-top")
                    // 刷新动画只包裹提示条，不挂整棵 LazyVStack，
                    // 避免刷新开关触发全列表布局动画插值。
                    Group {
                        if st.refreshing {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在刷新…")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .animation(.easeInOut(duration: 0.18), value: st.refreshing)
                    if !visiblePinned.isEmpty {
                        PinnedPostCarousel(
                            posts: visiblePinned,
                            isCurrentCategory: vm.category == category,
                            onOpen: onOpen
                        )
                    }
                    if st.posts.isEmpty && (st.loading || !st.loadedOnce)
                        && st.error == nil {
                        CategorySkeletonList()
                    } else if let e = st.error, st.posts.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text(e)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重试") {
                                Task { await vm.load(category: category, reset: true) }
                            }
                        }
                        .padding(30)
                    }
                    ForEach(visiblePosts, id: \.listID) { post in
                        FeedPostRow(post: post,
                                    isRead: local.readIDs.contains(post.id),
                                    onOpen: { onOpen(post) })
                            .task {
                                vm.prefetchAvatarsAhead(category: category, current: post)
                                await vm.loadMoreIfNeeded(category: category,
                                                          current: post)
                            }
                    }
                    // 过滤后可见条数过少时自动补拉下一页，防滚动卡死；
                    // 仅当前板块触发，相邻预加载页不后台连环请求；
                    // 出错时停（error 非空），避免失败死循环。
                    if vm.category == category, !st.ended, !st.loading,
                       st.error == nil, !st.posts.isEmpty,
                       visiblePosts.count < 12 {
                        Color.clear
                            .frame(height: 1)
                            .task(id: "\(st.page)-\(visiblePosts.count)") {
                                await vm.loadNextPageIfNeeded(category: category)
                            }
                    }
                    if st.loading && !st.refreshing && !st.posts.isEmpty {
                        ProgressView().padding(20)
                    }
                    Color.clear.frame(height: 130 - AppSettings.bottomBarDownShift)
                }
                .scrollChromeTracker(id: "home-\(category.rawValue)")
                .hideSystemRefreshIndicator()
            }
            .refreshable {
                chrome.expand()
                await vm.refresh(category: category)
            }
            .scrollBounceBehavior(.always)
            .scrollChrome(chrome, id: "home-\(category.rawValue)")
            .onChange(of: scrollTopTick) { _, _ in
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo("home-top", anchor: .top)
                }
            }
        }
    }
}

/// 首次滑入未加载板块时的骨架屏占位。
private struct CategorySkeletonList: View {
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<6, id: \.self) { _ in
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.secondary.opacity(pulse ? 0.12 : 0.22))
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(pulse ? 0.12 : 0.22))
                            .frame(height: 14)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(pulse ? 0.10 : 0.18))
                            .frame(width: 160, height: 10)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(Color.secondary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 14,
                                                 style: .continuous))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9)
                .repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

// MARK: - 置顶帖轮播（信息流样式 + 可滑动圆点指示器 + 自动轮播）

/// 置顶帖轮播组件：
/// - 帖子区域采用与列表一致的信息流排版（头像、标题、橙色置顶书签、元信息与浏览/评论数）
/// - 支持在帖子区域左右滑动无缝循环切换，也支持直接点击或左右拖动下方圆点指示器切换
/// - 约 4 秒自动轮播，手动滑动/拖动圆点/滚离顶部/切后台时自动暂停或重置计时
private struct PinnedPostCarousel: View {
    let posts: [PostSummary]
    let isCurrentCategory: Bool
    var onOpen: (PostSummary) -> Void

    /// 只监听离散 isAtTop（翻转才发布），不随滚动每像素重绘。
    @ObservedObject private var topState = ScrollChromeController.shared.topState
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase

    /// 多于一条时复制 3 份槽位 `[0..<count, count..<2*count, 2*count..<3*count]`，
    /// 默认停在中间一份，滑入首尾副本后在动画结束时无动画回中，实现首尾无缝循环。
    @State private var currentSlot: Int = 0
    @State private var isVisible = false
    @State private var isScrubbingDots = false
    @State private var lastInteractionAt = Date.distantPast
    @State private var isProgrammaticJump = false
    @State private var recenterTask: Task<Void, Never>?
    /// 已回中过的置顶 ID 集合：LazyVStack 滑回 onAppear 时 ID 没变
    /// 就不强制重置回第 0 条，只有首次出现 / ID 变化才回中。
    @State private var centeredPostIDs: [Int] = []

    private let autoPlayInterval: TimeInterval = 4.0

    private var count: Int { posts.count }
    private var copies: Int { count > 1 ? 3 : 1 }
    private var totalSlots: Int { count * copies }
    private var middleStart: Int { count > 1 ? count : 0 }

    private var currentIndex: Int {
        guard count > 0 else { return 0 }
        let mod = currentSlot % count
        return mod >= 0 ? mod : mod + count
    }

    private var isClarityPinned: Bool {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        return theme.id.usesClarityChrome || settings.feedTemplate == .clarity
    }

    private var rowHeight: CGFloat {
        // 容纳顶部元信息行 + 舒适两行标题 + 底部数据行；清朗风格为紧凑两层结构
        let scale = max(1, settings.baseFontSize / 16.0)
        return (isClarityPinned ? 84 : 96) * settings.layout * scale
    }

    var body: some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        let isZhihu = (settings.feedTemplate == .zhihu)
        let isCleanCard = (theme.id == .cleanCard)
        let isClarity = theme.id.usesClarityChrome || settings.feedTemplate == .clarity
        let isCard = (isZhihu || isCleanCard || settings.feedTemplate == .modernCard || settings.feedTemplate == .softCard || theme.listLayout != .flush)
        let shape = RoundedRectangle(cornerRadius: isCleanCard ? 14 : (isZhihu ? 12 : max(theme.cardCornerRadius, 14)), style: .continuous)
        let cardBg: Color = (isZhihu && theme.id == .liquid && !settings.hasCustomPageBackground)
            ? (theme.isDark ? Color(red: 0.118, green: 0.118, blue: 0.133) : Color.white)
            : (theme.id == .liquid && !theme.isDark && !settings.hasCustomPageBackground ? Color.white : theme.surfaceBackground)
        let inner = VStack(spacing: 0) {
            if count == 1, let first = posts.first {
                PinnedPostRow(
                    post: first,
                    onOpen: { onOpen(first) }
                )
            } else if count > 1 {
                TabView(selection: $currentSlot) {
                    ForEach(0..<totalSlots, id: \.self) { slot in
                        let post = posts[slot % count]
                        PinnedPostRow(
                            post: post,
                            onOpen: { onOpen(post) }
                        )
                        .tag(slot)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: rowHeight)

                pageDots
            }
        }
        Group {
            if isCard {
                inner
                    .background(cardBg, in: shape)
                    .overlay(
                        shape.stroke((isZhihu || isCleanCard) ? Color.clear : theme.borderColor.opacity(0.8),
                                     lineWidth: (isZhihu || isCleanCard) ? 0 : 0.6)
                            .allowsHitTesting(false)
                    )
                    .shadow(
                        color: isCleanCard && !theme.isDark ? Color.black.opacity(0.025) : .clear,
                        radius: isCleanCard ? 4 : 0,
                        x: 0,
                        y: isCleanCard ? 1 : 0
                    )
                    .padding(.horizontal, isCleanCard ? 10 : (isZhihu ? 6 : 14))
                    .padding(.bottom, isZhihu ? 8 : 6)
            } else {
                VStack(spacing: 0) {
                    inner
                    Divider()
                        .overlay(theme.dividerColor)
                        .padding(.horizontal, isClarity ? 16 : 18)
                }
                .background(isClarity ? theme.surfaceBackground : Color.clear)
                .padding(.bottom, isClarity ? 0 : 2)
            }
        }
        .onAppear {
            isVisible = true
            let ids = posts.map(\.id)
            if centeredPostIDs != ids {
                centeredPostIDs = ids
                resetToMiddle()
            }
            prefetchAvatars()
        }
        .onDisappear {
            isVisible = false
            recenterTask?.cancel()
        }
        .onChange(of: posts.map(\.id)) { _, newIDs in
            recenterTask?.cancel()
            centeredPostIDs = newIDs
            resetToMiddle()
            prefetchAvatars()
        }
        .onChange(of: currentSlot) { _, newSlot in
            if !isProgrammaticJump {
                lastInteractionAt = Date()
            }
            isProgrammaticJump = false

            recenterTask?.cancel()
            guard count > 1,
                  newSlot < middleStart || newSlot >= middleStart + count
            else { return }

            let targetSlot = middleStart + ((newSlot % count) + count) % count
            recenterTask = Task {
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard !Task.isCancelled, currentSlot == newSlot else { return }
                jumpWithoutAnimation(to: targetSlot)
            }
        }
        // 任务只在可自动轮播时存在：滚离顶部/拖圆点/切后台/不可见
        // 时直接结束，不再每 500ms 后台唤醒轮询。
        .task(id: shouldAutoPlay) {
            guard shouldAutoPlay else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled,
                      shouldAutoPlay,
                      currentSlot < totalSlots,
                      Date().timeIntervalSince(lastInteractionAt) >= autoPlayInterval
                else { continue }

                let nextSlot: Int
                if currentSlot + 1 < totalSlots {
                    nextSlot = currentSlot + 1
                } else {
                    nextSlot = middleStart + ((currentSlot + 1) % count)
                }
                isProgrammaticJump = true
                lastInteractionAt = Date()
                withAnimation(.easeInOut(duration: 0.45)) {
                    currentSlot = nextSlot
                }
            }
        }
    }

    private var shouldAutoPlay: Bool {
        count > 1 && isVisible && isCurrentCategory && topState.isAtTop
            && !isScrubbingDots && scenePhase == .active
    }

    /// 帖子下方可点击、可左右滑动切换的圆点指示器
    private var pageDots: some View {
        let dotSize: CGFloat = 6
        let dotSpacing: CGFloat = 7
        let horizontalPad: CGFloat = 14
        let totalDotsWidth = CGFloat(count) * dotSize + CGFloat(max(count - 1, 0)) * dotSpacing

        return HStack(spacing: dotSpacing) {
            ForEach(0..<count, id: \.self) { i in
                Circle()
                    .fill(i == currentIndex ? settings.accent : Color.secondary.opacity(0.28))
                    .frame(width: dotSize, height: dotSize)
                    .scaleEffect(i == currentIndex ? 1.15 : 1.0)
                    .animation(.easeInOut(duration: 0.2), value: currentIndex)
            }
        }
        .padding(.horizontal, horizontalPad)
        .padding(.top, 2)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard count > 1 else { return }
                    isScrubbingDots = true
                    lastInteractionAt = Date()
                    let relativeX = value.location.x - horizontalPad
                    let fraction = min(max(relativeX / max(totalDotsWidth, 1), 0), 0.9999)
                    let targetIndex = Int(fraction * CGFloat(count))
                    if targetIndex != currentIndex {
                        selectPage(targetIndex, haptic: true)
                    }
                }
                .onEnded { _ in
                    isScrubbingDots = false
                    lastInteractionAt = Date()
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("置顶帖轮播指示器")
        .accessibilityValue("第 \(currentIndex + 1) 条，共 \(count) 条")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                selectPage((currentIndex + 1) % count, haptic: false)
            case .decrement:
                selectPage((currentIndex - 1 + count) % count, haptic: false)
            @unknown default:
                break
            }
        }
    }

    private func selectPage(_ targetIndex: Int, haptic: Bool) {
        guard count > 1, targetIndex >= 0, targetIndex < count else { return }
        let targetSlot = middleStart + targetIndex
        // 已在目标槽位：不设 isProgrammaticJump（否则 onChange 不触发、
        // 标志卡死，后续手动滑动被误判为程序跳转）。
        guard targetSlot != currentSlot else {
            isProgrammaticJump = false
            lastInteractionAt = Date()
            return
        }
        recenterTask?.cancel()
        isProgrammaticJump = true
        lastInteractionAt = Date()
        withAnimation(.easeInOut(duration: 0.28)) {
            currentSlot = targetSlot
        }
        if haptic {
            let generator = UISelectionFeedbackGenerator()
            generator.selectionChanged()
        }
    }

    private func resetToMiddle() {
        lastInteractionAt = Date()
        jumpWithoutAnimation(to: middleStart)
    }

    private func jumpWithoutAnimation(to slot: Int) {
        guard slot != currentSlot else {
            isProgrammaticJump = false
            return
        }
        isProgrammaticJump = true
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            currentSlot = slot
        }
    }

    private func prefetchAvatars() {
        let items = posts.map { (uid: $0.authorUID, pageURL: $0.avatarURL) }
        Task { await ImageLoader.shared.prefetchAvatars(items) }
    }
}

/// 单条置顶轮播帖子行：头像 + 标题 + 橙色置顶书签 + 作者/时间/分类 + 浏览/评论数
private struct PinnedPostRow: View {
    let post: PostSummary
    var onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var local: LocalStore

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }

    var body: some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        let isClarity = theme.id.usesClarityChrome || settings.feedTemplate == .clarity
        let isCard = (settings.feedTemplate == .modernCard || settings.feedTemplate == .softCard || theme.listLayout != .flush)
        let isRead = local.readIDs.contains(post.id)

        if isClarity {
            let metaColor: Color = theme.isDark ? Color.white.opacity(0.50) : Color.black.opacity(0.42)
            let metricColor: Color = theme.isDark ? Color.white.opacity(0.48) : Color.black.opacity(0.40)
            let metaText: String = {
                var parts: [String] = []
                if !post.author.isEmpty { parts.append(post.author) }
                if !timeLabel.isEmpty { parts.append(timeLabel) }
                if !post.category.isEmpty { parts.append(post.category) }
                return parts.joined(separator: " · ")
            }()

            HStack(alignment: .top, spacing: 11 * settings.layout) {
                AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                           size: 36 * settings.layout, name: post.author)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 6 * settings.layout) {
                    HStack(alignment: .top, spacing: 5) {
                        Text(post.title)
                            .font(settings.font(15.5 * settings.layoutFontScale,
                                                weight: isRead ? .regular : .medium))
                            .lineSpacing(3)
                            .foregroundColor(isRead ? .secondary : (theme.isDark ? Color.white.opacity(0.95) : Color(red: 0.08, green: 0.08, blue: 0.09)))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 13))
                            .foregroundColor(theme.accent)
                            .padding(.top, 2)
                    }

                    HStack(spacing: 8) {
                        if !metaText.isEmpty {
                            Text(metaText)
                                .font(settings.font(12 * settings.layoutFontScale))
                                .foregroundColor(metaColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if post.locked {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9.5))
                                .foregroundColor(metaColor)
                        }
                        Spacer(minLength: 4)
                        if post.countsKnown != false {
                            HStack(spacing: 10) {
                                HStack(spacing: 3) {
                                    Image(systemName: "eye").font(.system(size: 11))
                                    Text(formatCount(post.views))
                                        .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                                }
                                HStack(spacing: 3) {
                                    Image(systemName: "bubble.left").font(.system(size: 10.5))
                                    Text(verbatim: formatCount(post.comments))
                                        .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                                }
                            }
                            .foregroundColor(metricColor)
                            .fixedSize()
                        }
                    }
                }
            }
            .padding(.horizontal, isCard ? 14 : 16)
            .padding(.top, 10 * settings.layout)
            .padding(.bottom, 4 * settings.layout)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }
        } else {
            VStack(alignment: .leading, spacing: 7 * settings.layout) {
                HStack(spacing: 6) {
                    HStack(spacing: 2.5) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text("置顶")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundColor(theme.accent)

                    if !post.author.isEmpty {
                        Text("·")
                            .foregroundColor(.secondary.opacity(0.5))
                        AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                                   size: 16 * settings.layout, name: post.author)
                        Text(post.author)
                            .font(settings.font(11.5 * settings.layoutFontScale, weight: .medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    if !timeLabel.isEmpty {
                        Text("· \(timeLabel)")
                            .font(settings.font(11.5 * settings.layoutFontScale))
                            .foregroundColor(.secondary.opacity(0.75))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !post.category.isEmpty {
                        Text(post.category)
                            .font(settings.font(11 * settings.layoutFontScale, weight: .medium))
                            .foregroundColor(.secondary.opacity(0.85))
                            .lineLimit(1)
                    }
                }

                Text(post.title)
                    .font(settings.font(15.5 * settings.layoutFontScale, weight: isRead ? .regular : .medium))
                    .lineSpacing(3)
                    .foregroundColor(isRead ? .secondary : .primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 10) {
                    if post.locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary.opacity(0.8))
                    }
                    if let r = post.requiredLevel, r > 0 {
                        Text(r == 255 ? "私密" : "Lv.\(r)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(theme.accent.opacity(0.9))
                    }
                    if post.countsKnown != false {
                        HStack(spacing: 3) {
                            Image(systemName: "eye").font(.system(size: 10))
                            Text(formatCount(post.views))
                                .font(settings.font(11 * settings.layoutFontScale).monospacedDigit())
                        }
                        .foregroundColor(.secondary.opacity(0.72))
                        HStack(spacing: 3) {
                            Image(systemName: "bubble.right").font(.system(size: 10))
                            Text(verbatim: formatCount(post.comments))
                                .font(settings.font(11 * settings.layoutFontScale).monospacedDigit())
                        }
                        .foregroundColor(.secondary.opacity(0.78))
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, isCard ? 14 : 18)
            .padding(.top, 11 * settings.layout)
            .padding(.bottom, 5 * settings.layout)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }
        }
    }
}
