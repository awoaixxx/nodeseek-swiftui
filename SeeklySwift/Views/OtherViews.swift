import SwiftUI
import WebKit
import PhotosUI

struct HistoryView: View {
    let chrome: ScrollChromeController
    @EnvironmentObject var local: LocalStore
    @EnvironmentObject var settings: AppSettings
    @State private var target: PostListTarget?
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if local.history.isEmpty {
                        Text("暂无浏览历史").foregroundColor(.secondary).padding(40)
                    }
                    ForEach(local.history, id: \.listID) { post in
                        FeedPostRow(post: post,
                                    onOpen: { target = .post(post) })
                    }
                    Color.clear.frame(height: 110 - AppSettings.bottomBarDownShift)
                }
                .scrollChromeTracker(id: "history")
            }
            .scrollChrome(chrome, id: "history")
            .appPageBackground()
            .navigationTitle(settings.t("历史"))
            .toolbar {
                if !local.history.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("清空") { local.clearHistory() }
                    }
                }
            }
            .postListDestination($target)
            .onChange(of: target?.id) { _, id in if id != nil { chrome.expand() } }
        }
    }
}

struct SearchView: View {
    let chrome: ScrollChromeController
    @EnvironmentObject var local: LocalStore
    @EnvironmentObject var settings: AppSettings
    @State private var keyword = ""
    @State private var results: [PostSummary] = []
    @State private var loading = false
    @State private var error: String?
    @State private var target: PostListTarget?
    @State private var hotPeriod: HotPeriod = .realtime
    @State private var hotCache: [HotPeriod: [PostSummary]] = [:]
    @State private var hotLoading = false
    @State private var searchTask: Task<Void, Never>?
    /// 递增令牌：旧搜索被取消后其 defer/回写不得清掉新搜索的加载态或覆盖结果。
    @State private var searchToken = 0
    /// 已搜索态与未搜索（历史+热榜）彻底拆开：空结果不再被热榜顶走。
    @State private var hasSearched = false
    @State private var lastSearchedKeyword = ""
    /// 搜索范围与板块筛选（1.5）：帖子/用户双胶囊，
    /// 帖子模式横向板块胶囊（与首页可见板块顺序一致）。
    @State private var scope: SearchScope = .posts
    @State private var selectedCategory: Category = .all
    @State private var userResults: [UserSearchItem] = []
    /// 60 秒内存短期缓存：重复搜/点历史词秒出，下拉刷新 force 跳过。
    /// 帖子 key = 词|板块，用户 key = 词，各自独立互不串扰。
    @State private var searchCache: [String: (time: Date, posts: [PostSummary])] = [:]
    @State private var userSearchCache: [String: (time: Date, users: [UserSearchItem])] = [:]
    @FocusState private var focused: Bool

    private var currentHot: [PostSummary] { hotCache[hotPeriod] ?? [] }

    /// 关键词屏蔽视图层过滤（受「同时过滤搜索与热榜」开关控制）
    private var visibleHot: [PostSummary] {
        guard settings.blockedKeywordsIncludeSearch else { return currentHot }
        let keywords = settings.blockedKeywords
        return currentHot.filter {
            !settings.isPostBlocked($0, cachedKeywords: keywords)
        }
    }
    private var visibleResults: [PostSummary] {
        guard settings.blockedKeywordsIncludeSearch else { return results }
        let keywords = settings.blockedKeywords
        return results.filter {
            !settings.isPostBlocked($0, cachedKeywords: keywords)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    // 1. 搜索框 + 右侧主题色「搜索」按钮
                    searchBarRow
                    // 2. 「帖子 / 用户」双胶囊切换
                    scopeCapsules
                    // 3. 板块筛选胶囊（仅帖子模式）
                    if scope == .posts {
                        categoryCapsules
                    }

                    // 2. 搜索历史（排在热榜上方）
                    if !hasSearched && !local.searchKeywords.isEmpty {
                        HStack {
                            Text("搜索历史").font(settings.font(15, weight: .semibold))
                            Spacer()
                            Button("清空") { local.clearKeywords() }.font(.footnote)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)

                        SearchTagFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach(local.searchKeywords, id: \.self) { k in
                                Button(k) {
                                    keyword = k
                                    triggerSearch(k)
                                }
                                .font(.footnote)
                                .lineLimit(1)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Color.secondary.opacity(0.1))
                                .cornerRadius(16)
                                .foregroundColor(.primary)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                    }

                    // 3. 热榜（实时 / 日 / 周）
                    if !hasSearched {
                        HStack(spacing: 8) {
                            Image(systemName: "flame.fill").foregroundColor(.red)
                            Text("热榜").font(settings.font(15, weight: .semibold))
                            Spacer()
                            Picker("", selection: $hotPeriod) {
                                ForEach(HotPeriod.allCases) { p in
                                    Text(p.rawValue).tag(p)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 156)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)

                        if hotLoading && currentHot.isEmpty {
                            ProgressView().padding(24)
                        } else if currentHot.isEmpty {
                            Button("热榜加载失败，点击重试") {
                                Task { await loadHot(period: hotPeriod, force: true) }
                            }
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .padding(24)
                        } else {
                            if visibleHot.isEmpty {
                                Text("热榜帖子已被关键词屏蔽")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .padding(24)
                            }
                            ForEach(Array(visibleHot.prefix(20).enumerated()), id: \.element.id) { i, post in
                                HStack(spacing: 4) {
                                    Text(verbatim: String(i + 1))
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundColor(i < 3 ? .red : .secondary)
                                        .frame(width: 28)
                                        .contentShape(Rectangle())
                                        .onTapGesture { target = .post(post); local.recordView(post) }
                                    PostRow(post: post,
                                            isRead: local.readIDs.contains(post.id),
                                            onOpen: { target = .post(post); local.recordView(post) })
                                }
                                Divider().padding(.leading, 16)
                            }
                        }
                    }

                    if hasSearched {
                        if loading {
                            VStack(spacing: 10) {
                                ProgressView()
                                Text("正在搜索「\(lastSearchedKeyword)」…")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        } else if let error {
                            VStack(spacing: 12) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.system(size: 28))
                                    .foregroundColor(.secondary)
                                Text(error)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                HStack(spacing: 12) {
                                    Button("重试") {
                                        triggerSearch(lastSearchedKeyword,
                                                      force: true)
                                    }
                                    .buttonStyle(.bordered)
                                    Button("返回热榜") { resetSearchToHome() }
                                        .buttonStyle(.bordered)
                                }
                                .font(.footnote)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 48)
                        } else if scope == .users {
                            userResultsContent
                        } else if results.isEmpty {
                            VStack(spacing: 12) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 32, weight: .light))
                                    .foregroundColor(Color.secondary.opacity(0.7))
                                Text("未找到与「\(lastSearchedKeyword)」相关的帖子")
                                    .font(settings.font(15, weight: .medium))
                                    .foregroundColor(.primary)
                                    .multilineTextAlignment(.center)
                                Text("可以尝试更换关键词、缩短词组或使用英文关键词")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                if selectedCategory != .all {
                                    Button("在全部板块中搜索") {
                                        selectedCategory = .all
                                        triggerSearch(lastSearchedKeyword)
                                    }
                                    .font(.footnote)
                                    .buttonStyle(.bordered)
                                    .padding(.top, 4)
                                }
                                Button("清空并返回热榜") { resetSearchToHome() }
                                    .font(.footnote)
                                    .buttonStyle(.bordered)
                                    .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 52)
                        } else if visibleResults.isEmpty {
                            Text("搜索结果已被关键词屏蔽")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        } else {
                            ForEach(visibleResults, id: \.listID) { post in
                                FeedPostRow(post: post,
                                            isRead: local.readIDs.contains(post.id),
                                            onOpen: { target = .post(post); local.recordView(post) })
                            }
                        }
                    }
                    Color.clear.frame(height: 110 - AppSettings.bottomBarDownShift)
                }
                .scrollChromeTracker(id: "search")
            }
            .refreshable {
                if !hasSearched {
                    await loadHot(period: hotPeriod, force: true)
                } else {
                    searchTask?.cancel()
                    searchToken += 1
                    await performSearch(
                        lastSearchedKeyword.isEmpty ? keyword : lastSearchedKeyword,
                        token: searchToken, force: true)
                }
            }
            .scrollBounceBehavior(.always)
            .scrollChrome(chrome, id: "search")
            .appPageBackground()
            .navigationTitle(settings.t("搜索"))
            .postListDestination($target)
            .onChange(of: target?.id) { _, id in if id != nil { chrome.expand() } }
            .task(id: hotPeriod) { await loadHot(period: hotPeriod, force: false) }
        }
    }

    // MARK: 搜索页顶部组件（拆小视图防 body 类型推断超时）

    private var searchBarRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField(scope == .posts ? "搜索帖子" : "搜索用户",
                          text: $keyword)
                    .focused($focused)
                    .submitLabel(.search)
                    .onSubmit { triggerSearch(keyword) }
                    .onChange(of: keyword) { _, newVal in
                        if newVal.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty
                            && hasSearched {
                            resetSearchToHome()
                        }
                    }
                if !keyword.isEmpty {
                    Button {
                        resetSearchToHome()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(18)

            Button("搜索") {
                triggerSearch(keyword)
            }
            .font(settings.font(15, weight: .semibold))
            .foregroundColor(
                keyword.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty
                    ? Color.secondary : settings.accent
            )
            .disabled(keyword.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    private var scopeCapsules: some View {
        HStack(spacing: 8) {
            ForEach(SearchScope.allCases) { item in
                let active = (scope == item)
                Button {
                    guard scope != item else { return }
                    withAnimation(.easeInOut(duration: 0.18)) {
                        scope = item
                    }
                    let q = (hasSearched ? lastSearchedKeyword : keyword)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if hasSearched && !q.isEmpty {
                        triggerSearch(q)
                    }
                } label: {
                    Text(item.rawValue)
                        .font(settings.font(
                            14, weight: active ? .semibold : .regular))
                        .foregroundColor(active ? Color.primary : Color.secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(active
                                ? Color.secondary.opacity(0.15)
                                : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, scope == .posts ? 10 : 6)
    }

    private var categoryCapsules: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(settings.visibleCategories) { cat in
                    let active = (selectedCategory == cat)
                    Button {
                        guard selectedCategory != cat else { return }
                        withAnimation(.easeInOut(duration: 0.18)) {
                            selectedCategory = cat
                        }
                        if hasSearched && !lastSearchedKeyword.isEmpty {
                            triggerSearch(lastSearchedKeyword)
                        }
                    } label: {
                        Text(cat.rawValue)
                            .font(settings.font(
                                14, weight: active ? .semibold : .regular))
                            .foregroundColor(active ? Color.white : Color.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                Capsule().fill(active
                                    ? settings.accent
                                    : Color.secondary.opacity(0.12))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var userResultsContent: some View {
        if userResults.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "person.slash")
                    .font(.system(size: 30, weight: .light))
                    .foregroundColor(Color.secondary.opacity(0.7))
                Text("未找到与「\(lastSearchedKeyword)」相关的用户")
                    .font(settings.font(15, weight: .medium))
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.center)
                Text("请检查用户名拼写，或尝试输入更完整的用户名")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Button("清空并返回热榜") { resetSearchToHome() }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 52)
        } else {
            ForEach(userResults) { user in
                VStack(spacing: 0) {
                    UserSearchRow(user: user) {
                        target = .user(uid: user.uid, name: user.name)
                    }
                    Divider().padding(.leading, 68)
                }
            }
        }
    }

    private func loadHot(period: HotPeriod, force: Bool) async {
        if !force, let cached = hotCache[period], !cached.isEmpty {
            hotLoading = false
            return
        }
        hotLoading = true
        // 切到别的周期后，旧请求的收尾不得清掉新周期的加载态。
        defer { if hotPeriod == period { hotLoading = false } }
        if let list = try? await PostRepository().hot(period: period), !list.isEmpty {
            hotCache[period] = list
        }
    }

    private func resetSearchToHome() {
        searchTask?.cancel()
        searchToken += 1
        keyword = ""
        lastSearchedKeyword = ""
        hasSearched = false
        results = []
        userResults = []
        error = nil
        loading = false
    }

    private func triggerSearch(_ k: String, force: Bool = false) {
        let t = k.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else {
            resetSearchToHome()
            return
        }
        focused = false
        searchTask?.cancel()
        searchToken += 1
        let token = searchToken
        searchTask = Task { await performSearch(t, token: token, force: force) }
    }

    private func performSearch(_ k: String, token: Int,
                               force: Bool = false) async {
        let t = k.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let activeScope = scope
        let activeCategory = selectedCategory
        local.addKeyword(t)
        lastSearchedKeyword = t
        hasSearched = true
        error = nil
        switch activeScope {
        case .posts:
            let cacheKey = "\(t.lowercased())|\(activeCategory.rawValue)"
            if !force, let hit = searchCache[cacheKey],
               Date().timeIntervalSince(hit.time) < 60 {
                results = hit.posts
                loading = false
                return
            }
            loading = true
            defer { if token == searchToken { loading = false } }
            do {
                let list = try await PostRepository().search(
                    t, page: 1, category: activeCategory)
                guard !Task.isCancelled, token == searchToken else { return }
                results = list
                searchCache[cacheKey] = (Date(), list)
                let firstAvatars = list.prefix(10).map {
                    (uid: $0.authorUID, pageURL: $0.avatarURL)
                }
                if !firstAvatars.isEmpty {
                    Task { await ImageLoader.shared.prefetchAvatars(firstAvatars) }
                }
            } catch {
                guard !Task.isCancelled, token == searchToken else { return }
                results = []
                self.error = error.localizedDescription
            }
        case .users:
            let cacheKey = t.lowercased()
            if !force, let hit = userSearchCache[cacheKey],
               Date().timeIntervalSince(hit.time) < 60 {
                userResults = hit.users
                loading = false
                return
            }
            loading = true
            defer { if token == searchToken { loading = false } }
            do {
                let users = try await PostRepository().searchUsers(t)
                guard !Task.isCancelled, token == searchToken else { return }
                userResults = users
                userSearchCache[cacheKey] = (Date(), users)
                let firstAvatars = users.prefix(10).map {
                    (uid: Optional($0.uid), pageURL: $0.avatarURL)
                }
                if !firstAvatars.isEmpty {
                    Task { await ImageLoader.shared.prefetchAvatars(firstAvatars) }
                }
            } catch {
                guard !Task.isCancelled, token == searchToken else { return }
                userResults = []
                self.error = error.localizedDescription
            }
        }
    }
}

/// 用户搜索结果行：头像/用户名/等级/简介/主题·回复·加入，点击进主页。
private struct UserSearchRow: View {
    let user: UserSearchItem
    let onOpen: () -> Void
    @EnvironmentObject var settings: AppSettings

    private var statsText: String {
        var parts: [String] = []
        if let p = user.postCount { parts.append("主题 \(p)") }
        if let c = user.commentCount { parts.append("回复 \(c)") }
        if let j = user.joinedText, !j.isEmpty { parts.append("加入 \(j)") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            AvatarView(uid: user.uid, pageURL: user.avatarURL,
                       size: 42, name: user.name)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(user.name)
                        .font(settings.font(15, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if let lv = user.level {
                        LevelBadge(level: lv)
                    }
                }
                if let bio = user.bio, !bio.isEmpty {
                    Text(bio)
                        .font(settings.font(13))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                if !statsText.isEmpty {
                    Text(statsText)
                        .font(settings.font(12))
                        .foregroundColor(Color.secondary.opacity(0.85))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color.secondary.opacity(0.6))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
    }
}

/// 左对齐固定间距流式布局：每个搜索历史标签按自身内容宽度排布，
/// 水平与垂直间距严格固定，超出行宽自动换行。
private struct SearchTagFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize,
                      subviews: Subviews,
                      cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let itemW = min(size.width, maxWidth)
            if x > 0 && x + itemW > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += itemW + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : max(0, x - horizontalSpacing),
                      height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect,
                       proposal: ProposedViewSize,
                       subviews: Subviews,
                       cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let itemW = min(size.width, maxWidth)
            if x > bounds.minX && x + itemW > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y),
                          proposal: ProposedViewSize(width: itemW, height: size.height))
            x += itemW + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Messages
struct MessagesView: View {
    let chrome: ScrollChromeController
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var threads: [MessageThread] = []
    @State private var loading = false
    @State private var refreshing = false
    @State private var error: String?
    @State private var msgTarget: MsgTarget?
    @State private var showLogin = false
    @State private var unreadReply = 0
    @State private var unreadAtMe = 0
    /// 服务端私信未读总数：末条是自己发出时列表行不亮红点，
    /// 但更早的对方私信仍可能未读，全部已读入口要能覆盖。
    @State private var unreadMessage = 0
    @State private var markingAll = false
    @ObservedObject private var lotteryStore = LotteryNotifyStore.shared

    private var hasAnyUnread: Bool {
        unreadReply > 0 || unreadAtMe > 0 || unreadMessage > 0
            || lotteryStore.totalUnmutedUnread(settings: settings) > 0
            || threads.contains { $0.unread > 0 && !settings.isThreadMuted(AppSettings.muteKey(forThreadUID: $0.uid)) }
    }
    /// 上次加载所属账号：切号后先清旧账号列表与角标，
    /// 免得加载失败时还留着上个号的私信/未读数。
    @State private var loadedAccountID: String?

    private var isLoggedIn: Bool {
        session.isLoggedIn || session.currentUser != nil
    }

    enum NoticeKind: String, Hashable {
        case reply, mention
        var title: String { self == .reply ? "回复我的" : "@ 我的" }
    }

    enum MsgTarget: Identifiable, Hashable {
        case chat(MessageThread)
        case user(uid: Int, name: String)
        case notice(NoticeKind)
        case myComments(uid: Int)
        case lottery(LotteryNotificationKind)
        var id: String {
            switch self {
            case .chat(let t): return "c-\(t.uid)"
            case .user(let uid, let name): return "u-\(uid)-\(name)"
            case .notice(let k): return "n-\(k.rawValue)"
            case .myComments(let uid): return "mc-\(uid)"
            case .lottery(let k): return "l-\(k.rawValue)"
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if refreshing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在刷新…").font(.footnote).foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }

                    // 顶部三宫格快捷入口（回复我的 / @ 我的 / 我的评论）
                    shortcutRow

                    Divider()
                        .padding(.top, 6)

                    // 抽奖通知 / 开奖通知 / 中奖通知（本地持久化，支持免打扰）
                    lotteryNotificationRows

                    // 下方：未登录引导 或 私聊消息列表
                    if !isLoggedIn {
                        loggedOutPlaceholder
                    } else {
                        if loading && threads.isEmpty {
                            ProgressView().padding(32)
                        }
                        if let error {
                            Text(error)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .padding(16)
                        }
                        ForEach(threads) { t in
                            chatThreadRow(t)
                            Divider().padding(.leading, 74)
                        }
                        if threads.isEmpty && !loading && error == nil {
                            VStack(spacing: 8) {
                                Image(systemName: "bubble.left.and.bubble.right")
                                    .font(.system(size: 32))
                                    .foregroundColor(.secondary.opacity(0.6))
                                Text("暂无私聊消息")
                                    .font(settings.font(14))
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 56)
                        }
                    }

                    Color.clear.frame(height: 110 - AppSettings.bottomBarDownShift)
                }
                .animation(.easeInOut(duration: 0.2), value: refreshing)
                .scrollChromeTracker(id: "messages")
            }
            .scrollChrome(chrome, id: "messages")
            .refreshable {
                chrome.expand()
                refreshing = true
                defer { refreshing = false }
                await load()
            }
            .scrollBounceBehavior(.always)
            .appPageBackground()
            .navigationTitle(settings.t("消息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isLoggedIn && hasAnyUnread {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await markAllRead() }
                        } label: {
                            HStack(spacing: 5) {
                                if markingAll {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "checkmark.circle")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                Text(settings.t("全部已读"))
                                    .font(settings.font(13, weight: .semibold))
                            }
                            .foregroundColor(.primary)
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                        }
                        .buttonStyle(.plain)
                        .glassCapsule(radius: 18)
                        .disabled(markingAll)
                        .accessibilityLabel("全部已读")
                    }
                }
            }
            .sheet(isPresented: $showLogin) { LoginSheet() }
            .navigationDestination(item: $msgTarget) { t in
                switch t {
                case .chat(let thread):
                    ChatView(thread: thread)
                case .user(let uid, let name):
                    UserProfileView(uid: uid, name: name)
                case .notice(let kind):
                    NoticeListView(kind: kind, chrome: chrome)
                case .myComments(let uid):
                    // 我的评论：复用现有 MyContentListView 真实数据
                    // （PostRepository.userPosts tab=comments），无新接口。
                    MyContentListView(uid: uid, tab: "comments", title: "我的评论")
                case .lottery(let kind):
                    LotteryNotificationListView(kind: kind)
                }
            }
            .task(id: "\(session.currentID)-\(isLoggedIn)") { await load() }
            .onReceive(NotificationCenter.default.publisher(for: .nsUnreadDidChange)) { _ in
                Task { await refreshSilently() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await refreshSilently() }
                }
            }
            .onChange(of: msgTarget) { oldVal, newVal in
                // 从 @我 / 回复我的 / 私信返回消息首页时，
                // 立即同步最新角标与会话列表。
                if oldVal != nil && newVal == nil {
                    Task { await refreshSilently() }
                }
            }
        }
    }

    // MARK: 顶部三宫格
    private var shortcutRow: some View {
        HStack(spacing: 0) {
            shortcutButton(
                title: "回复我的",
                icon: "arrowshape.turn.up.left.fill",
                color: .orange,
                badge: unreadReply
            ) {
                if isLoggedIn {
                    chrome.expand()
                    msgTarget = .notice(.reply)
                } else {
                    showLogin = true
                }
            }
            shortcutButton(
                title: "@ 我的",
                icon: "at",
                color: .blue,
                badge: unreadAtMe
            ) {
                if isLoggedIn {
                    chrome.expand()
                    msgTarget = .notice(.mention)
                } else {
                    showLogin = true
                }
            }
            shortcutButton(
                title: "我的评论",
                icon: "ellipsis.message.fill",
                color: .green,
                badge: 0
            ) {
                if !isLoggedIn {
                    showLogin = true
                } else if let uid = session.currentUser?.uid, uid > 0 {
                    chrome.expand()
                    msgTarget = .myComments(uid: uid)
                } else {
                    // 已登录但 currentUser 还没拉到：先补拉再进，
                    // 不让宫格点了没反应。
                    Task {
                        if let u = try? await PostRepository().currentUser() {
                            session.setCurrentUser(u)
                            chrome.expand()
                            msgTarget = .myComments(uid: u.uid)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    private func shortcutButton(title: String, icon: String, color: Color,
                                badge: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 9) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(color.opacity(0.14))
                        .frame(width: 56, height: 56)
                        .overlay {
                            Image(systemName: icon)
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundColor(color)
                        }
                    if badge > 0 {
                        Text(badge > 99 ? "99+" : "\(badge)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.red)
                            .clipShape(Capsule())
                            .offset(x: 6, y: -5)
                    }
                }
                Text(title)
                    .font(settings.font(13, weight: .medium))
                    .foregroundColor(.primary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 未登录引导（对照参考图）
    private var loggedOutPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 44, weight: .regular))
                .foregroundColor(.secondary.opacity(0.75))
                .padding(.bottom, 4)
            Text("登录后才能看消息")
                .font(settings.font(16, weight: .semibold))
                .foregroundColor(.primary)
            Text("回复、@ 和私信都属于你的账号内容")
                .font(settings.font(13.5))
                .foregroundColor(.secondary)
            Button {
                showLogin = true
            } label: {
                Text("去登录")
                    .font(settings.font(15, weight: .medium))
                    .foregroundColor(settings.accent)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    // MARK: 抽奖 / 开奖 / 中奖通知行
    @ViewBuilder
    private var lotteryNotificationRows: some View {
        let showKinds: [LotteryNotificationKind] = [
            .won, .participated, .discovered
        ].filter { kind in
            if kind == .won {
                return !lotteryStore.items(for: .won).isEmpty
            }
            if kind == .participated {
                return !lotteryStore.items(for: .participated).isEmpty
            }
            return settings.notifyLottery || !lotteryStore.items(for: .discovered).isEmpty
        }
        ForEach(showKinds, id: \.rawValue) { kind in
            lotteryThreadRow(kind)
            Divider().padding(.leading, 74)
        }
    }

    private func lotteryThreadRow(_ kind: LotteryNotificationKind) -> some View {
        let items = lotteryStore.items(for: kind)
        let latest = items.first
        let unread = lotteryStore.unreadCount(for: kind)
        let muted = settings.isThreadMuted(kind.muteKey)
        let iconColor: Color = kind == .won ? .orange : (kind == .participated ? .blue : .red)
        let subtitle: String = {
            guard let latest else {
                switch kind {
                case .discovered:   return "含开奖链接的新帖会推送到这里"
                case .participated: return "参与抽奖后在此提醒开奖"
                case .won:          return "中奖后直接在这里通知"
                }
            }
            if kind == .won {
                let rank = latest.winnerRank.map { "第\($0)名" } ?? "已中奖"
                return "恭喜中奖：\(latest.prizeText)（\(rank)）"
            }
            return latest.postTitle
        }()
        let timeLabel: String = {
            guard let date = latest?.createdAt else { return "" }
            let diff = Int(Date().timeIntervalSince(date))
            if diff < 60 { return "刚刚" }
            if diff < 3600 { return "\(diff / 60)分钟前" }
            if diff < 86400 { return "\(diff / 3600)小时前" }
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M/d"
            return f.string(from: date)
        }()

        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(iconColor.opacity(0.14))
                    .frame(width: 46, height: 46)
                Image(systemName: kind.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(iconColor)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(kind.title)
                        .font(settings.font(15, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer()
                    if muted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary.opacity(0.75))
                    }
                    if !timeLabel.isEmpty {
                        Text(timeLabel).font(.footnote).foregroundColor(.secondary)
                    }
                }
                HStack {
                    Text(subtitle)
                        .font(settings.font(14))
                        .foregroundColor(kind == .won && latest != nil ? .orange : .secondary)
                        .lineLimit(1)
                    Spacer()
                    if unread > 0 {
                        if muted {
                            Circle()
                                .fill(Color.secondary.opacity(0.55))
                                .frame(width: 8, height: 8)
                        } else {
                            Text(verbatim: unread > 99 ? "99+" : String(unread))
                                .font(.caption2)
                                .foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.red)
                                .clipShape(Capsule())
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            chrome.expand()
            msgTarget = .lottery(kind)
        }
        .contextMenu {
            Button {
                settings.toggleThreadMuted(kind.muteKey)
            } label: {
                Label(muted ? "取消免打扰" : "消息免打扰",
                      systemImage: muted ? "bell.fill" : "bell.slash.fill")
            }
            if unread > 0 {
                Button {
                    lotteryStore.markAllRead(for: kind)
                } label: {
                    Label("标记已读", systemImage: "checkmark.circle")
                }
            }
        }
    }

    // MARK: 私聊单行
    private func chatThreadRow(_ t: MessageThread) -> some View {
        let muteKey = AppSettings.muteKey(forThreadUID: t.uid)
        let muted = settings.isThreadMuted(muteKey)
        return HStack(spacing: 12) {
            UserProfileTap(uid: t.uid, name: sanitizedDisplayName(t.name, uid: t.uid),
                           onTap: { msgTarget = .user(uid: $0, name: $1) }) {
                AvatarView(uid: t.uid, pageURL: t.avatarURL, size: 46,
                           name: sanitizedDisplayName(t.name, uid: t.uid))
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(sanitizedDisplayName(t.name, uid: t.uid))
                        .font(settings.font(15, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .padding(.vertical, 2)
                    Spacer()
                    if muted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary.opacity(0.75))
                    }
                    Text(t.timeText).font(.footnote).foregroundColor(.secondary)
                }
                HStack {
                    Text(t.lastText)
                        .font(settings.font(14))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if t.unread > 0 {
                        if muted {
                            Circle()
                                .fill(Color.secondary.opacity(0.55))
                                .frame(width: 8, height: 8)
                        } else {
                            Text(verbatim: String(t.unread))
                                .font(.caption2)
                                .foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.red)
                                .clipShape(Capsule())
                        }
                    } else if t.lastMine {
                        Text(t.lastViewed ? "已读" : "未读")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(t.lastViewed ? Color.secondary.opacity(0.75) : settings.accent)
                            .fixedSize()
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { msgTarget = .chat(t) }
        .contextMenu {
            Button {
                settings.toggleThreadMuted(muteKey)
            } label: {
                Label(muted ? "取消免打扰" : "消息免打扰",
                      systemImage: muted ? "bell.fill" : "bell.slash.fill")
            }
        }
    }

    private func load() async {
        let accountID = session.currentID
        if loadedAccountID != accountID {
            threads = []
            unreadReply = 0
            unreadAtMe = 0
            unreadMessage = 0
            loadedAccountID = accountID
        }
        guard isLoggedIn else {
            threads = []
            unreadReply = 0
            unreadAtMe = 0
            unreadMessage = 0
            loading = false
            error = nil
            return
        }
        loading = true
        error = nil
        defer { loading = false }

        async let countsTask = MessageRepository().unreadBreakdown()
        do {
            let list = try await MessageRepository().threads()
            guard !Task.isCancelled, session.currentID == accountID else { return }
            threads = list
        } catch {
            guard !Task.isCancelled, session.currentID == accountID else { return }
            self.error = error.localizedDescription
        }
        // 私信列表失败时角标也照常更新，不留旧数。
        let counts = await countsTask
        guard !Task.isCancelled, session.currentID == accountID else { return }
        unreadReply = counts.reply
        unreadAtMe = counts.atMe
        unreadMessage = counts.message
    }

    /// 一键全部已读：只对存在未读的分类并发调用
    /// markViewed?all=true（回复/@/私信）；成功的分类本地
    /// 立即清零，任一失败不假清，静默刷新按服务端真实
    /// 状态回滚展示。成功后广播刷新底栏总未读角标。
    private func markAllRead() async {
        guard !markingAll, hasAnyUnread else { return }
        lotteryStore.markAllRead()
        let accountID = session.currentID
        markingAll = true
        defer { markingAll = false }

        let needReply = unreadReply > 0
        let needAtMe = unreadAtMe > 0
        let needMessage = unreadMessage > 0 || threads.contains { $0.unread > 0 }
        let repo = MessageRepository()

        var replyOK = !needReply
        var atMeOK = !needAtMe
        var messageOK = !needMessage
        await withTaskGroup(of: (String, Bool).self) { group in
            if needReply {
                group.addTask { ("reply", (try? await repo.markAllNoticesViewed(type: "reply")) != nil) }
            }
            if needAtMe {
                group.addTask { ("mention", (try? await repo.markAllNoticesViewed(type: "mention")) != nil) }
            }
            if needMessage {
                group.addTask { ("message", (try? await repo.markAllMessagesViewed()) != nil) }
            }
            for await (kind, ok) in group {
                switch kind {
                case "reply": replyOK = ok
                case "mention": atMeOK = ok
                default: messageOK = ok
                }
            }
        }

        // 切号后不把旧账号的清零结果写到新账号界面上。
        guard session.currentID == accountID else { return }
        if replyOK { unreadReply = 0 }
        if atMeOK { unreadAtMe = 0 }
        if messageOK {
            unreadMessage = 0
            for idx in threads.indices {
                threads[idx].unread = 0
            }
        }
        if replyOK && atMeOK && messageOK {
            error = nil
        } else {
            await refreshSilently()
            if session.currentID == accountID {
                error = "部分标记已读失败，已按服务端状态刷新"
            }
        }
        NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
    }

    /// 前台静默刷新三宫格未读角标与私信列表
    /// （不触发 loading 全屏转圈闪烁；请求失败保留旧值）。
    private func refreshSilently() async {
        guard isLoggedIn else { return }
        let accountID = session.currentID
        async let countsTask = MessageRepository().unreadBreakdownIfAvailable()
        async let threadsTask = try? MessageRepository().threads()
        let (counts, list) = await (countsTask, threadsTask)
        guard !Task.isCancelled, session.currentID == accountID else { return }
        if let counts {
            unreadReply = counts.reply
            unreadAtMe = counts.atMe
            unreadMessage = counts.message
        }
        if let list {
            threads = list
        }
    }
}

/// 二级页：回复我的 / @ 我的通知列表
struct NoticeListView: View {
    let kind: MessagesView.NoticeKind
    let chrome: ScrollChromeController
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @State private var notices: [NoticeItem] = []
    @State private var loading = false
    @State private var markingAll = false
    @State private var error: String?
    @State private var target: Target?
    /// 上次加载所属账号：切号后先清旧账号通知不残留。
    @State private var loadedAccountID: String?

    enum Target: Identifiable, Hashable {
        case post(pid: Int, floor: Int?)
        case user(uid: Int, name: String)
        var id: String {
            switch self {
            case .post(let pid, let floor): return "p-\(pid)-\(floor ?? 0)"
            case .user(let uid, let name): return "u-\(uid)-\(name)"
            }
        }
    }

    private var hasUnread: Bool {
        notices.contains { $0.unread }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if loading && notices.isEmpty { ProgressView().padding(28) }
                if let error {
                    Text(error).font(.footnote).foregroundColor(.secondary).padding(16)
                }
                ForEach(notices) { n in
                    noticeRow(n)
                    Divider().padding(.leading, 16)
                }
                if notices.isEmpty && !loading && error == nil {
                    Text("暂无通知").foregroundColor(.secondary).padding(40)
                }
            }
        }
        .refreshable { await load() }
        .scrollBounceBehavior(.always)
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if hasUnread {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await markAllRead() }
                    } label: {
                        HStack(spacing: 5) {
                            if markingAll {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "checkmark.circle")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            Text(settings.t("全部已读"))
                                .font(settings.font(13, weight: .semibold))
                        }
                        .foregroundColor(.primary)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                    }
                    .buttonStyle(.plain)
                    .glassCapsule(radius: 18)
                    .disabled(markingAll)
                    .accessibilityLabel("全部已读")
                }
            }
        }
        .hidesBottomBar()
        .glassBackButton()
        .navigationDestination(item: $target) { t in
            switch t {
            case .post(let pid, let floor):
                PostDetailView(
                    summary: PostSummary(
                        id: pid, title: "", author: "", authorUID: nil,
                        avatarURL: nil, level: nil, timeText: "", category: "",
                        views: 0, comments: 0, countsKnown: false),
                    initialFloor: floor)
            case .user(let uid, let name):
                UserProfileView(uid: uid, name: name)
            }
        }
        .task(id: session.currentID) { await load() }
    }

    @ViewBuilder
    private func noticeRow(_ n: NoticeItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            // 消息场景（非帖子列表）：点头像进对方主页，整行进帖子。
            if let uid = n.uid, uid > 0 {
                UserProfileTap(uid: uid, name: "",
                               onTap: { target = .user(uid: $0, name: $1) }) {
                    AvatarView(uid: uid, pageURL: n.avatarURL, size: 38, name: n.title)
                }
            } else {
                Color.clear.frame(width: 38, height: 38)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if n.unread {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                    }
                    Text(n.title.isEmpty ? "通知" : n.title)
                        .font(settings.font(15, weight: n.unread ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    Spacer()
                    Text(n.timeText).font(.footnote).foregroundColor(.secondary)
                }
                HStack {
                    Text(n.body)
                        .font(settings.font(14))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer()
                    if n.postID != nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(Color.secondary.opacity(0.6))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            if n.unread {
                markItemRead(n)
            }
            if let pid = n.postID, pid > 0 {
                chrome.expand()
                target = .post(pid: pid, floor: n.floor)
            } else if let uid = n.uid, uid > 0 {
                chrome.expand()
                target = .user(uid: uid, name: "")
            }
        }
    }

    /// 乐观更新单条已读并异步提交服务端；接口失败回滚红点，
    /// 成功后广播全局未读数刷新（消息页三宫格 + 底栏徽标）。
    private func markItemRead(_ item: NoticeItem) {
        if let idx = notices.firstIndex(where: { $0.id == item.id }) {
            notices[idx].unread = false
        }
        guard let numericID = Int(item.id), numericID > 0 else { return }
        let kindRaw = kind.rawValue
        Task {
            do {
                try await MessageRepository().markNoticeViewed(type: kindRaw, ids: [numericID])
                NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
            } catch {
                await MainActor.run {
                    if let idx = notices.firstIndex(where: { $0.id == item.id }) {
                        notices[idx].unread = true
                    }
                }
            }
        }
    }

    private func markAllRead() async {
        guard !markingAll, hasUnread else { return }
        markingAll = true
        defer { markingAll = false }
        let snapshot = notices
        for i in notices.indices {
            notices[i].unread = false
        }
        do {
            try await MessageRepository().markAllNoticesViewed(type: kind.rawValue)
            NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
        } catch {
            notices = snapshot
            self.error = "标记全部已读失败：\(error.localizedDescription)"
        }
    }

    private func load() async {
        let accountID = session.currentID
        if loadedAccountID != accountID {
            notices = []
            loadedAccountID = accountID
        }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let list = try await MessageRepository().notifications(type: kind.rawValue)
            guard !Task.isCancelled, session.currentID == accountID else { return }
            notices = list
        } catch {
            guard !Task.isCancelled, session.currentID == accountID else { return }
            self.error = error.localizedDescription
        }
    }
}

struct ChatView: View {
    var thread: MessageThread
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    @State private var messages: [ChatMessage] = []
    @State private var text = ""
    @State private var loading = false
    @State private var error: String?
    @State private var toast: String?
    @State private var sending = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showNodeImageAuth = false
    @State private var uploadingImage = false
    /// 气泡链接与顶栏头像统一原生路由：帖子(+楼层)/用户主页。
    private enum ChatNavTarget: Identifiable, Hashable {
        case post(pid: Int, floor: Int?)
        case user(uid: Int, name: String)
        var id: String {
            switch self {
            case .post(let pid, let floor): return "p-\(pid)-\(floor ?? 0)"
            case .user(let uid, let name): return "u-\(uid)-\(name)"
            }
        }
    }
    @State private var navTarget: ChatNavTarget?
    @State private var webSheet: WebSheetURL?
    @State private var showBlockConfirm = false
    @State private var blocking = false

    private var peerName: String {
        sanitizedDisplayName(thread.name, uid: thread.uid)
    }

    private var canSend: Bool {
        !sending && !uploadingImage
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isSystemThread: Bool {
        let lower = peerName.lowercased()
        return thread.uid == 1 || peerName.contains("系统") || lower.contains("system")
    }

    /// 气泡链接原生路由：站内帖子带 #楼层定位、用户进主页、
    /// 其余站内页登录态内嵌网页，真外链按链接打开方式设置。
    private func handleChatLink(_ url: URL) {
        if RichLink.handle(
            url,
            onMention: { uid, name in
                guard !isSystemThread else { return }
                navTarget = .user(uid: uid, name: name)
            },
            onPost: { pid in
                navTarget = .post(pid: pid, floor: nil)
            },
            onPostFloor: { pid, floor in
                navTarget = .post(pid: pid, floor: floor)
            },
            onInternalWeb: { webURL in
                webSheet = WebSheetURL(url: webURL)
            }
        ) != nil {
            return
        }
        ExternalLinkOpener.open(url)
    }

    /// 第 idx 条消息前是否显示居中时间分隔胶囊（首条 / 相隔 ≥5 分钟 /
    /// 相对时间文案变化），取消每条气泡下方的重复时间。
    private func shouldShowTimeHeader(at idx: Int) -> Bool {
        guard idx > 0 else { return !chatTimeLabel(for: messages[idx]).isEmpty }
        let curr = messages[idx]
        let prev = messages[idx - 1]
        if let d1 = prev.createdAt, let d2 = curr.createdAt {
            return abs(d2.timeIntervalSince(d1)) >= 300
        }
        return curr.timeText != prev.timeText && !curr.timeText.isEmpty
    }

    /// 第 idx 条是否为同一发送方连续分组的首条（头像显示与气泡圆角）。
    private func isGroupStart(at idx: Int) -> Bool {
        guard idx > 0 else { return true }
        if shouldShowTimeHeader(at: idx) { return true }
        return messages[idx].mine != messages[idx - 1].mine
    }

    /// 时间分隔胶囊中文文案（刚刚/今天/昨天/月日/年月日），
    /// 解析不到 Date 时回退原始 timeText（just now 译为刚刚）。
    private func chatTimeLabel(for message: ChatMessage) -> String {
        guard let date = message.createdAt else {
            return message.timeText == "just now" ? "刚刚" : message.timeText
        }
        let now = Date()
        if abs(now.timeIntervalSince(date)) < 60 {
            return "刚刚"
        }
        let cal = Calendar.current
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(date) {
            df.dateFormat = "HH:mm"
            return "今天 \(df.string(from: date))"
        }
        if cal.isDateInYesterday(date) {
            df.dateFormat = "HH:mm"
            return "昨天 \(df.string(from: date))"
        }
        if cal.component(.year, from: date) == cal.component(.year, from: now) {
            df.dateFormat = "M月d日 HH:mm"
        } else {
            df.dateFormat = "yyyy年M月d日 HH:mm"
        }
        return df.string(from: date)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if loading && messages.isEmpty {
                        ProgressView().padding(28)
                    }
                    if !loading && messages.isEmpty && error == nil {
                        emptyPlaceholder
                    }
                    ForEach(Array(messages.enumerated()), id: \.element.id) { idx, m in
                        messageCell(idx: idx, message: m)
                    }
                    Color.clear.frame(height: 12)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(chatPageBackground.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await load() }
            .onChange(of: messages.count) { _, _ in
                if let last = messages.last {
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                chatTopBar
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                chatBottomArea
            }
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassCapsule(radius: 18)
                    .padding(.top, 64)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .navigationBarHidden(true)
        .background(SwipeBackEnabler())
        .hidesBottomBar()
        .navigationDestination(item: $navTarget) { target in
            switch target {
            case .post(let pid, let floor):
                PostDetailView(
                    summary: PostSummary(
                        id: pid, title: "", author: "", authorUID: nil,
                        avatarURL: nil, level: nil, timeText: "", category: "",
                        views: 0, comments: 0, countsKnown: false),
                    initialFloor: floor)
            case .user(let uid, let name):
                UserProfileView(uid: uid, name: name)
            }
        }
        .sheet(item: $webSheet) { item in
            NavigationStack {
                SiteWebView(url: item.url)
                    .navigationTitle("网页")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("关闭") { webSheet = nil }
                        }
                    }
            }
        }
        .alert("屏蔽 \(peerName)", isPresented: $showBlockConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认屏蔽", role: .destructive) {
                Task { await blockPeer() }
            }
        } message: {
            Text("屏蔽后将不再看到对方的内容，可随时在「我的 → 屏蔽」解除。")
        }
        .task { await load() }
        .task(id: "\(scenePhase == .active)-\(thread.uid)") {
            // 停留在对话页且在前台时每 10 秒静默拉新消息；
            // 退出对话或退后台自动停止，不打断输入草稿。
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    return
                }
                guard !Task.isCancelled, !loading, !sending, !uploadingImage else { continue }
                await pollNewMessagesSilently()
            }
        }
        .sheet(isPresented: $showNodeImageAuth) {
            NodeImageAuthSheet { showPhotoPicker = true }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $photoItems,
            maxSelectionCount: 9,
            matching: .images
        )
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await uploadPhotos(items) }
        }
    }

    // MARK: - 方案 A 悬浮液态玻璃三段顶栏
    private var chatTopBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .glassCapsule(radius: 20)
            .accessibilityLabel("返回")

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Button { navTarget = .user(uid: thread.uid, name: peerName) } label: {
                    AvatarView(uid: thread.uid, pageURL: thread.avatarURL,
                               size: 28, name: peerName)
                }
                .buttonStyle(.plain)
                Text(peerName)
                    .font(settings.font(15, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
            }
            .padding(.leading, 6)
            .padding(.trailing, 14)
            .frame(height: 40)
            .glassCapsule(radius: 20)

            Spacer(minLength: 4)

            let muteKey = AppSettings.muteKey(forThreadUID: thread.uid)
            let isMuted = settings.isThreadMuted(muteKey)
            Menu {
                Button {
                    navTarget = .user(uid: thread.uid, name: peerName)
                } label: {
                    Label("查看对方主页", systemImage: "person.crop.circle")
                }
                Button {
                    settings.toggleThreadMuted(muteKey)
                } label: {
                    Label(isMuted ? "取消免打扰" : "消息免打扰",
                          systemImage: isMuted ? "bell.fill" : "bell.slash.fill")
                }
                Button {
                    Task { await load() }
                } label: {
                    Label("刷新私信记录", systemImage: "arrow.clockwise")
                }
                Divider()
                Button(role: .destructive) {
                    showBlockConfirm = true
                } label: {
                    Label("屏蔽对方", systemImage: "hand.raised")
                }
                .disabled(blocking)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.primary)
                    .frame(width: 40, height: 40)
            }
            .glassCapsule(radius: 20)
            .accessibilityLabel("更多操作")
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(
            LinearGradient(
                colors: [
                    chatPageBackground,
                    chatPageBackground.opacity(0.88),
                    chatPageBackground.opacity(0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    private var chatPageBackground: Color {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        if settings.hasCustomPageBackground { return theme.pageBackground }
        return theme.id == .liquid ? theme.separatorColor : theme.pageBackground
    }

    // MARK: - 方案 A 悬浮液态玻璃胶囊底栏
    private var chatBottomArea: some View {
        VStack(spacing: 6) {
            if let error {
                Text(error)
                    .font(.footnote)
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
            }
            chatInputBar
        }
        .background(
            LinearGradient(
                colors: [
                    chatPageBackground.opacity(0),
                    chatPageBackground.opacity(0.92),
                    chatPageBackground
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if toast == message { toast = nil }
        }
    }

    private func blockPeer() async {
        guard !blocking else { return }
        blocking = true
        defer { blocking = false }
        do {
            try await PostRepository().blockMember(name: peerName)
            error = nil
            showToast("已屏蔽 \(peerName)")
        } catch {
            self.error = "屏蔽失败：\(error.localizedDescription)"
        }
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 30))
                .foregroundColor(Color.secondary.opacity(0.5))
            Text("暂无私信记录，发一句打个招呼吧")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    @ViewBuilder
    private func messageCell(idx: Int, message m: ChatMessage) -> some View {
        let showTime = shouldShowTimeHeader(at: idx)
        let groupStart = isGroupStart(at: idx)
        VStack(spacing: 0) {
            if showTime {
                Text(chatTimeLabel(for: m))
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    .padding(.top, idx == 0 ? 6 : 16)
                    .padding(.bottom, 10)
            }
            ChatMessageRow(
                message: m,
                isGroupStart: groupStart,
                peerUID: thread.uid,
                peerName: peerName,
                peerAvatarURL: thread.avatarURL,
                myUID: session.currentUser?.uid ?? 0,
                myName: session.currentUser?.displayName ?? "",
                myAvatarURL: session.currentUser?.avatarURL,
                disableUserProfileLinks: isSystemThread,
                onTapPeerAvatar: { navTarget = .user(uid: thread.uid, name: peerName) },
                onLink: { handleChatLink($0) }
            )
            .padding(.top, showTime ? 0 : (groupStart ? 14 : 4))
        }
        .id(m.id)
    }

    private var chatInputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            photoButton
            TextField("发送私信…", text: $text, axis: .vertical)
                .font(settings.font(15))
                .lineLimit(1...5)
                .padding(.vertical, 7)
                .padding(.horizontal, 4)
            sendButton
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .glassCapsule(radius: 24)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var photoButton: some View {
        Button {
            if NodeImageKey.isAuthorized { showPhotoPicker = true }
            else { showNodeImageAuth = true }
        } label: {
            Group {
                if uploadingImage {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 34, height: 34)
            .background(Circle().fill(Color.secondary.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("上传图片")
        .disabled(uploadingImage || sending)
    }

    private var sendButton: some View {
        Button {
            Task { await send() }
        } label: {
            Group {
                if sending {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(canSend ? Color.white : Color.secondary)
                }
            }
            .frame(width: 34, height: 34)
            .background(
                Circle().fill(canSend ? settings.accent : Color.secondary.opacity(0.16))
            )
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityLabel("发送")
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            messages = try await MessageRepository().conversation(uid: thread.uid)
            error = nil
            // 进入对话把对方未读私信标记已读（message/markViewed），
            // 成功后广播刷新消息页与底栏未读数；标记失败不假清，
            // 广播仍按服务端真实计数刷新。
            let unreadIDs = messages
                .filter { !$0.mine && !$0.viewed }
                .compactMap { Int($0.id) }
                .filter { $0 > 0 }
            if !unreadIDs.isEmpty {
                try? await MessageRepository().markMessagesViewed(ids: unreadIDs)
            }
            NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    /// 停留在对话页时静默拉取最新私信，仅消息有变化时更新
    /// （messages.count 变化会触发既有滚到底部），避免无意义
    /// 重绘和打断输入；新到的对方消息顺手标记已读再广播，
    /// 免得正看着对话底栏却亮红点。
    private func pollNewMessagesSilently() async {
        let accountID = session.currentID
        do {
            let latest = try await MessageRepository().conversation(uid: thread.uid)
            guard !Task.isCancelled, session.currentID == accountID else { return }
            let hasContentChange = latest.count != messages.count
                || latest.last?.id != messages.last?.id
            // 对方读了消息但未回复：条数/末条不变，只有 viewed
            // 翻转，也要刷新气泡旁「未读 → 已读」回执；此时不
            // 重复 markMessagesViewed、不广播、不触发滚底
            // （滚底监听 messages.count）。
            let hasViewedChange = !hasContentChange
                && zip(latest, messages).contains { $0.id != $1.id || $0.viewed != $1.viewed }
            if hasContentChange || hasViewedChange {
                messages = latest
                guard hasContentChange else { return }
                let unreadIDs = latest
                    .filter { !$0.mine && !$0.viewed }
                    .compactMap { Int($0.id) }
                    .filter { $0 > 0 }
                if !unreadIDs.isEmpty {
                    try? await MessageRepository().markMessagesViewed(ids: unreadIDs)
                }
                NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
            }
        } catch {
            // 静默轮询失败不弹红字打扰聊天，下次轮询自动重试
        }
    }

    private func send() async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sending else { return }
        sending = true
        error = nil
        defer { sending = false }
        do {
            try await MessageRepository().send(uid: thread.uid, content: trimmed)
            messages.append(
                ChatMessage(
                    id: UUID().uuidString,
                    mine: true,
                    text: trimmed,
                    timeText: "刚刚",
                    createdAt: Date(),
                    viewed: false
                )
            )
            text = ""
        } catch {
            self.error = "发送失败：\(error.localizedDescription)"
        }
    }

    private func uploadPhotos(_ items: [PhotosPickerItem]) async {
        guard !uploadingImage else { photoItems = []; return }
        uploadingImage = true
        error = nil
        defer {
            uploadingImage = false
            photoItems = []
        }
        let result = await MultiImageUploader.upload(items: items) { current, total, _ in
            if total > 1 {
                Task { @MainActor in showToast("正在上传 \(current)/\(total)…") }
            }
        }
        if !result.urls.isEmpty {
            if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
            text += result.urls.map { "![图片](\($0))" }.joined(separator: "\n") + "\n"
        }
        if result.failedCount > 0 {
            self.error = result.urls.isEmpty
                ? "图片上传失败：\(result.lastError ?? "")"
                : "已上传 \(result.urls.count) 张，\(result.failedCount) 张失败"
        } else if result.urls.count > 1 {
            showToast("已插入 \(result.urls.count) 张图片")
        }
    }
}

/// 单条私信行：头像占位 + 气泡内容（对方头像点击进主页）
private struct ChatMessageRow: View {
    let message: ChatMessage
    let isGroupStart: Bool
    let peerUID: Int
    let peerName: String
    let peerAvatarURL: String?
    let myUID: Int
    let myName: String
    let myAvatarURL: String?
    var disableUserProfileLinks: Bool = false
    let onTapPeerAvatar: () -> Void
    let onLink: (URL) -> Void
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if message.mine {
                Spacer(minLength: 44)
                HStack(alignment: .bottom, spacing: 6) {
                    Text(message.viewed ? "已读" : "未读")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(message.viewed ? Color.secondary.opacity(0.7) : settings.accent)
                        .fixedSize()
                        .padding(.bottom, 3)
                    ChatBubbleContent(text: message.text, mine: true,
                                      isGroupStart: isGroupStart,
                                      disableUserProfileLinks: disableUserProfileLinks,
                                      onLink: onLink)
                }
                if isGroupStart && myUID > 0 {
                    AvatarView(uid: myUID, pageURL: myAvatarURL, size: 34, name: myName)
                } else {
                    Color.clear.frame(width: 34, height: 1)
                }
            } else {
                if isGroupStart {
                    Button(action: onTapPeerAvatar) {
                        AvatarView(uid: peerUID, pageURL: peerAvatarURL, size: 34, name: peerName)
                    }
                    .buttonStyle(.plain)
                } else {
                    Color.clear.frame(width: 34, height: 1)
                }
                ChatBubbleContent(text: message.text, mine: false,
                                  isGroupStart: isGroupStart,
                                  disableUserProfileLinks: disableUserProfileLinks,
                                  onLink: onLink)
                Spacer(minLength: 44)
            }
        }
    }
}

/// 私信气泡渲染：拆分文本与 Markdown 图片，非对称圆角，长按复制。
/// 文本里的 [文本](url) 与裸链接渲染为可点击富文本（系统通知
/// 不再暴露原始 Markdown），点击走 onLink 原生路由。
private struct ChatBubbleContent: View {
    let text: String
    let mine: Bool
    let isGroupStart: Bool
    var disableUserProfileLinks: Bool = false
    let onLink: (URL) -> Void
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings

    private enum Segment: Identifiable {
        case text(Int, String)
        case image(Int, String)
        var id: Int {
            switch self {
            case .text(let i, _), .image(let i, _): return i
            }
        }
    }

    private var segments: [Segment] {
        let pattern = #"!\[[^\]]*\]\((https?://[^)\s]+)\)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else {
            return [.text(0, text)]
        }
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [.text(0, text)] }
        var out: [Segment] = []
        var cursor = 0
        var idx = 0
        for m in matches {
            if m.range.location > cursor {
                let piece = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { out.append(.text(idx, piece)); idx += 1 }
            }
            let url = ns.substring(with: m.range(at: 1))
            out.append(.image(idx, url)); idx += 1
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { out.append(.text(idx, tail)) }
        }
        return out
    }

    private var bubbleShape: UnevenRoundedRectangle {
        let big: CGFloat = 18
        let small: CGFloat = isGroupStart ? 6 : 14
        return UnevenRoundedRectangle(
            topLeadingRadius: mine ? big : small,
            bottomLeadingRadius: big,
            bottomTrailingRadius: big,
            topTrailingRadius: mine ? small : big,
            style: .continuous
        )
    }

    var body: some View {
        VStack(alignment: mine ? .trailing : .leading, spacing: 6) {
            ForEach(segments) { seg in
                switch seg {
                case .text(_, let str):
                    textBubble(str)
                case .image(_, let url):
                    RemoteImageView(url: url, maxHeight: 220, allowLongImageFold: false)
                        .frame(maxWidth: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }

    private func isUserProfileURL(_ url: URL) -> Bool {
        let comps = url.pathComponents.filter { $0 != "/" }
        if comps.count == 2 && comps[0] == "space" { return true }
        if url.path == "/member",
           URLComponents(url: url, resolvingAgainstBaseURL: false)?
               .queryItems?.contains(where: { $0.name == "t" }) == true {
            return true
        }
        return false
    }

    /// 解析消息中的 Markdown 链接 [文本](url) 与裸链接，生成
    /// 可点击富文本；对方气泡跟随主题色、自己气泡白色带下划线保对比度。
    /// 长按复制仍用原始文本 str，不受渲染影响。
    private func chatAttributedText(_ raw: String, mine: Bool) -> AttributedString {
        let linkTint: Color = mine ? Color.white : settings.accent
        let pattern = #"\[([^\]]+)\]\((https?://[^)\s]+|/[^)\s]+)\)|(https?://[^\s<>()]+)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else {
            return AttributedString(raw)
        }
        let ns = raw as NSString
        let matches = re.matches(in: raw,
                                 range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return AttributedString(raw) }
        var result = AttributedString()
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                let plain = ns.substring(
                    with: NSRange(location: cursor,
                                  length: m.range.location - cursor))
                result.append(AttributedString(plain))
            }
            if m.range(at: 1).location != NSNotFound,
               m.range(at: 2).location != NSNotFound {
                let label = ns.substring(with: m.range(at: 1))
                let urlStr = ns.substring(with: m.range(at: 2))
                var seg = AttributedString(label)
                if let url = RichLink.resolved(urlStr) {
                    if disableUserProfileLinks && isUserProfileURL(url) {
                        result.append(seg)
                    } else {
                        seg.link = url
                        seg.foregroundColor = linkTint
                        if mine { seg.underlineStyle = .single }
                        result.append(seg)
                    }
                } else {
                    result.append(seg)
                }
            } else if m.range(at: 3).location != NSNotFound {
                var urlStr = ns.substring(with: m.range(at: 3))
                // 裸链接尾随的中英文标点不进链接，留作普通文本。
                var trailing = ""
                let punct = CharacterSet(
                    charactersIn: ".,;:!?，。；：！？、）】」』")
                while let last = urlStr.unicodeScalars.last,
                      punct.contains(last) {
                    trailing = String(last) + trailing
                    urlStr.removeLast()
                }
                var seg = AttributedString(urlStr)
                if let url = URL(string: urlStr),
                   !(disableUserProfileLinks && isUserProfileURL(url)) {
                    seg.link = url
                    seg.foregroundColor = linkTint
                    if mine { seg.underlineStyle = .single }
                }
                result.append(seg)
                if !trailing.isEmpty {
                    result.append(AttributedString(trailing))
                }
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            result.append(AttributedString(ns.substring(from: cursor)))
        }
        return result
    }

    @ViewBuilder
    private func textBubble(_ str: String) -> some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        let accentGradient = LinearGradient(
            colors: [settings.accent, settings.accent.opacity(0.86)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        RichTextUIView(
            attr: chatAttributedText(str, mine: mine),
            size: 15,
            color: mine ? Color.white : Color.primary,
            linkColor: mine ? Color.white : settings.accent,
            linkUnderline: mine,
            lineSpacing: 3,
            shrinkToFit: true,
            onLink: onLink
        )
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background {
                if mine {
                    bubbleShape.fill(accentGradient)
                } else {
                    bubbleShape.fill(theme.surfaceBackground)
                }
            }
            .overlay {
                if !mine {
                    bubbleShape.stroke(theme.borderColor, lineWidth: max(theme.cardBorderWidth, 0.6))
                }
            }
            .shadow(color: theme.id == .minimal ? .clear : Color.black.opacity(mine ? 0.06 : 0.03), radius: 3, x: 0, y: 1)
            .contextMenu {
                Button {
                    UIPasteboard.general.string = str
                } label: {
                    Label("复制文本", systemImage: "doc.on.doc")
                }
            }
    }
}

// MARK: - User profile
struct UserProfileView: View {
    /// uid=0 表示按用户名直推进来（@点击），主页内先解析 uid，
    /// 解析中显示加载、失败可重试，绝不退回 WebView。
    @State var uid: Int
    var name: String
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) var dismiss
    private var activeTheme: AppTheme { settings.resolvedTheme(dark: scheme == .dark) }
    @State private var user: NSUser?
    @State private var tab = 0   // 0概况 1主题帖 2评论（照 Seekly 别人主页）
    @State private var posts: [PostSummary] = []
    @State private var comments: [PostSummary] = []
    @State private var loading = true
    @State private var error: String?
    @State private var following = false
    /// 关注请求在途锁，防连点把 add/del 发反。
    @State private var togglingFollow = false
    /// 主题帖/评论 Tab 的加载态/错误态/分页（P1-9）。
    /// userPosts(page:) 接口支持分页；无 hasMore 字段，
    /// 以「下一页为空或全是已见行」判定到底，不假分页。
    @State private var tabLoading = false
    @State private var tabError: String?
    @State private var loadingMoreTab = false
    @State private var postsPage = 0
    @State private var commentsPage = 0
    @State private var postsHasMore = false
    @State private var commentsHasMore = false
    /// posts/comments 当前所属 uid，uid 解析/变化时重置 Tab 数据。
    @State private var tabLoadedUID: Int?
    @State private var selected: PostSummary?
    @State private var toast: String?
    /// 介绍/签名/Readme 的 @ 与站内帖子链接共用单一目的地
    /// （同详情页，照 NS Connect 单一 push 路线）。
    @State private var target: ProfileTarget?
    enum ProfileTarget: Identifiable, Hashable {
        case mention(uid: Int, name: String)
        case post(pid: Int)
        case ruling(query: String)
        var id: String {
            switch self {
            case .mention(let uid, let name): return "u-\(uid)-\(name)"
            case .post(let pid): return "p-\(pid)"
            case .ruling(let q): return "r-\(q)"
            }
        }
    }
    private var displayName: String {
        // 传入的真用户名优先于占位名，资料没拉到时也不显示「用户{uid}」
        if let u = user, !isPlaceholderName(u.name) { return u.displayName }
        if !isPlaceholderName(name) { return sanitizedDisplayName(name, uid: uid) }
        return sanitizedDisplayName(user?.name ?? name, uid: uid)
    }
    private var isSelf: Bool { session.currentUser?.uid == uid }
    var body: some View {
        ScrollView {
            // 瀑布流自动加载：行直接平铺进外层 LazyVStack（与首页
            // 列表同一模式），嵌套懒栈会把内层当单个子项整段实现、
            // onAppear 全触发连环翻页。原 VStack spacing 10 的
            // 间距改由各区块 padding(.bottom, 10) 复原。
            LazyVStack(spacing: 0) {
                header.padding(.bottom, 10)
                if !isSelf && uid > 0 { actionButtons.padding(.bottom, 10) }
                tabBar.padding(.bottom, 10)
                if loading { ProgressView().padding(24) }
                if let error {
                    HStack(spacing: 10) {
                        Text(error).font(.footnote).foregroundColor(.secondary)
                        Button("重试") { Task { await load() } }
                            .font(.footnote.weight(.semibold))
                    }.padding(.horizontal, 16).padding(.bottom, 10)
                }
                if tab == 1 {
                    postsTabContent
                } else if tab == 2 {
                    commentsTabContent
                } else {
                    overview
                }
                Color.clear.frame(height: 40)
            }
            .padding(.top, 8)
        }
        .background(
            (settings.hasCustomPageBackground
                ? activeTheme.pageBackground
                : (activeTheme.id == .liquid ? activeTheme.separatorColor : activeTheme.pageBackground))
                .ignoresSafeArea()
        )
        .hidesBottomBar()
        .navigationBarHidden(true)
        .background(SwipeBackEnabler())
        .safeAreaInset(edge: .top) { topBar }
        .navigationDestination(item: $selected) {
            PostDetailView(summary: $0, initialFloor: $0.targetFloor)
        }
        // @/签名链接照视频正常推入，不用 fullScreenCover
        .navigationDestination(item: $target) { t in
            switch t {
            case .mention(let uid, let name):
                UserProfileView(uid: uid, name: name)
            case .post(let pid):
                PostDetailView(summary: PostSummary(
                    id: pid, title: "", author: "", authorUID: nil,
                    avatarURL: nil, level: nil, timeText: "", category: "",
                    views: 0, comments: 0, countsKnown: false))
            case .ruling(let query):
                RulingRecordsView(initialQuery: query)
            }
        }
        .task { await load() }
        .task(id: "\(uid)-\(tab)") { await loadTab() }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast).font(.footnote).foregroundColor(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.75)).cornerRadius(16)
                    .padding(.bottom, 30)
            }
        }
    }
    /// 主题帖 Tab：倒数第 3 条预加载 + 底部哨兵兜底，无「加载更多」按钮。
    @ViewBuilder
    private var postsTabContent: some View {
        if tabLoading && posts.isEmpty {
            ProgressView().padding(24)
        } else if let tabError, posts.isEmpty {
            tabErrorRow(tabError)
        } else if posts.isEmpty && uid > 0 {
            Text("暂无主题帖").foregroundColor(.secondary).padding(30)
        }
        ForEach(Array(posts.enumerated()), id: \.element.listID) { index, post in
            VStack(spacing: 0) {
                PostRow(post: withAuthor(post), dense: true,
                        onOpen: { selected = post })
                Divider().padding(.leading, 16)
            }
            .onAppear {
                if postsHasMore, !loadingMoreTab, tabError == nil,
                   index >= max(0, posts.count - 3) {
                    Task { await loadMoreTab() }
                }
            }
        }
        tabFooter(hasMore: postsHasMore, isEmpty: posts.isEmpty)
    }

    /// 评论 Tab：同主题帖的自动加载方式，行距 8 由行内 padding 复原。
    @ViewBuilder
    private var commentsTabContent: some View {
        if tabLoading && comments.isEmpty {
            ProgressView().padding(24)
        } else if let tabError, comments.isEmpty {
            tabErrorRow(tabError)
        } else if comments.isEmpty && uid > 0 {
            Text("暂无评论").foregroundColor(.secondary).padding(30)
        }
        ForEach(Array(comments.enumerated()), id: \.element.listID) { index, row in
            Button { selected = row } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title).font(settings.font(15, weight: .medium))
                        .foregroundColor(.primary).lineLimit(2)
                    if !row.category.isEmpty {
                        Text(row.category).font(settings.font(14))
                            .foregroundColor(.secondary).lineLimit(2)
                    }
                    if !row.timeText.isEmpty {
                        Text(row.timeText).font(.footnote).foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Color.secondary.opacity(0.07))
                .cornerRadius(14)
                .padding(.horizontal, 12)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 8)
            .onAppear {
                if commentsHasMore, !loadingMoreTab, tabError == nil,
                   index >= max(0, comments.count - 3) {
                    Task { await loadMoreTab() }
                }
            }
        }
        tabFooter(hasMore: commentsHasMore, isEmpty: comments.isEmpty)
    }

    /// 顶栏：返回圆钮 / 用户名 / ···圆钮（菜单只放真实动作）。
    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.primary).frame(width: 40, height: 40)
            }.glassCapsule(radius: 20)
            Spacer()
            Text(displayName).font(settings.font(16, weight: .semibold)).lineLimit(1)
            Spacer()
            // uid 未解析（<=0）时复制链接/UID、屏蔽都无意义且会复制错值，直接隐藏菜单。
            if uid > 0 {
            Menu {
                Button("复制主页链接") {
                    UIPasteboard.general.string = "\(NSConfig.base)/space/\(uid)"
                    showToast("已复制主页链接")
                }
                Button("复制 UID") {
                    UIPasteboard.general.string = "\(uid)"
                    showToast("已复制 UID")
                }
                if !isSelf {
                    Button("屏蔽该用户", role: .destructive) {
                        Task {
                            do {
                                try await PostRepository().blockMember(name: displayName)
                                showToast("已屏蔽")
                            } catch { showToast("屏蔽失败") }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.primary).frame(width: 40, height: 40)
            }.glassCapsule(radius: 20)
            } else {
                Color.clear.frame(width: 40, height: 40)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                AvatarView(uid: uid, pageURL: user?.avatarURL, size: 72, name: displayName)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(displayName).font(settings.font(19, weight: .bold))
                            .foregroundColor(.primary).lineLimit(1)
                        // 等级只显示真值：没拉到显示加载中/重试，绝不假 Lv0
                        if let lv = user?.level {
                            LevelBadge(level: lv)
                        } else if loading {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text("加载中").font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12)).cornerRadius(5)
                        } else {
                            Button { Task { await load() } } label: {
                                Text("等级加载失败 · 重试")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.12))
                                    .cornerRadius(5)
                            }.buttonStyle(.plain)
                        }
                        RoleBadges(roles: user?.roles ?? [],
                                   onBanTap: displayName.isEmpty ? nil : {
                                       target = .ruling(query: displayName)
                                   })
                        Spacer()
                    }
                    Text(verbatim: metaLine).font(.footnote).foregroundColor(.secondary)
                }
            }
            HStack(spacing: 0) {
                stat(user?.follows, "关注")
                stat(user?.fans, "粉丝")
                stat(user?.postCount, "主题帖")
                stat(user?.commentCount, "评论")
            }
        }
        .padding(16)
        .background(activeTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: max(activeTheme.cardCornerRadius, 14), style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: max(activeTheme.cardCornerRadius, 14), style: .continuous)
                .stroke(activeTheme.borderColor, lineWidth: max(activeTheme.cardBorderWidth, 0.5))
                .allowsHitTesting(false)
        )
        .padding(.horizontal, 12)
    }
    private var metaLine: String {
        var parts = uid > 0 ? ["UID \(uid)"] : [String]()
        if let days = user?.joinedDays { parts.append("加入 \(days) 天") }
        return parts.joined(separator: " · ")
    }
    private func stat(_ value: Int?, _ label: String) -> some View {
        VStack(spacing: 3) {
            Text(value.map(String.init) ?? (loading ? "…" : "—"))
                .font(settings.font(16, weight: .bold)).foregroundColor(.primary)
            Text(label).font(.footnote).foregroundColor(.secondary)
        }.frame(maxWidth: .infinity)
    }
    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button {
                guard uid > 0, !togglingFollow else { return }
                togglingFollow = true
                Task {
                    defer { togglingFollow = false }
                    do {
                        try await ActionRepository().follow(uid: uid)
                        following.toggle()
                        if var u = user {
                            u.fans = max(0, (u.fans ?? 0) + (following ? 1 : -1))
                            user = u
                        }
                    } catch { showToast("操作失败") }
                }
            } label: {
                Text(togglingFollow ? "…" : (following ? "已关注" : "关注"))
                    .font(settings.font(15, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 11)
                    .background(following ? Color.secondary.opacity(0.15) : settings.accent)
                    .foregroundColor(following ? .primary : .white)
                    .cornerRadius(12)
            }
            .disabled(togglingFollow || uid <= 0)
            NavigationLink {
                ChatView(thread: MessageThread(uid: uid, name: displayName,
                                               avatarURL: user?.avatarURL,
                                               lastText: "", timeText: ""))
            } label: {
                Text("私信").font(settings.font(15, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 11)
                    .background(activeTheme.surfaceBackground)
                    .foregroundColor(.primary)
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .stroke(activeTheme.borderColor, lineWidth: max(activeTheme.cardBorderWidth, 0.8)))
                    .cornerRadius(12)
            }
        }.padding(.horizontal, 12)
    }
    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(Array(["概况", "主题帖", "评论"].enumerated()), id: \.offset) { i, title in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { tab = i }
                } label: {
                    Text(title).font(settings.font(14, weight: tab == i ? .semibold : .regular))
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(tab == i ? Color.primary : Color.clear)
                        .foregroundColor(tab == i ? activeTheme.pageBackground : .secondary)
                        .cornerRadius(10)
                }.buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color.secondary.opacity(0.12))
        .cornerRadius(13)
        .padding(.horizontal, 12)
    }
    private var overview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("介绍").font(settings.font(15, weight: .semibold))
            // 介绍/签名/Readme 富文本：链接和 @ 都可点
            if let bio = user?.bio, !bio.isEmpty {
                RichTextView(text: bio, fontSize: 15, color: .primary,
                             onMention: { target = .mention(uid: $0, name: $1) },
                             onPost: { target = .post(pid: $0) })
            }
            if let sig = user?.signature, !sig.isEmpty {
                RichTextView(text: sig, fontSize: 14, color: settings.accent,
                             onMention: { target = .mention(uid: $0, name: $1) },
                             onPost: { target = .post(pid: $0) })
            }
            if let readme = user?.readme, !readme.isEmpty {
                // Readme 用块级渲染（与帖子正文同一套）：访客卡/
                // IP 卡等图片、带链接图片、表格/折叠都能显示，
                // 纯富文本会把 ![alt](url) 退化成 alt 文字（1.6）。
                BlocksView(blocks: MarkdownRender.blocks(readme),
                           onMention: { target = .mention(uid: $0, name: $1) },
                           onPost: { target = .post(pid: $0) })
            }
            if (user?.bio ?? "").isEmpty && (user?.signature ?? "").isEmpty
                && (user?.readme ?? "").isEmpty && !loading {
                Text("这个人很懒，什么都没写").font(settings.font(14)).foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(activeTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: max(activeTheme.cardCornerRadius, 14), style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: max(activeTheme.cardCornerRadius, 14), style: .continuous)
                .stroke(activeTheme.borderColor, lineWidth: max(activeTheme.cardBorderWidth, 0.5))
                .allowsHitTesting(false)
        )
        .padding(.horizontal, 12)
    }
    /// 主题帖行补作者 meta（list-discussions 不回作者/时间，框内只有
    /// 标题撑大框；作者用主页用户名，时间字段接口有则已在仓库层填）。
    private func withAuthor(_ post: PostSummary) -> PostSummary {
        var p = post
        if p.author.isEmpty { p.author = displayName }
        if p.authorUID == nil { p.authorUID = uid }
        if p.avatarURL == nil { p.avatarURL = "/avatar/\(uid).png" }
        return p
    }
    private func showToast(_ text: String) {
        toast = text
        Task { try? await Task.sleep(nanoseconds: 1_600_000_000); toast = nil }
    }
    private func load() async {
        loading = true; error = nil; defer { loading = false }
        if uid <= 0 {
            if let resolved = await PostRepository().resolveUID(name: name) {
                uid = resolved
            } else {
                error = "用户主页加载失败"; return
            }
        }
        do {
            let u = try await PostRepository().user(uid: uid)
            user = u; following = u.following
        } catch { self.error = error.localizedDescription }
    }
    /// Tab 首屏错误行（无数据时）：错误文案 + 重试，不再吞错闪「暂无」。
    private func tabErrorRow(_ message: String) -> some View {
        HStack(spacing: 10) {
            Text(message).font(.footnote).foregroundColor(.secondary)
            Button("重试") { Task { await loadTab(force: true) } }
                .font(.footnote.weight(.semibold))
        }.padding(.horizontal, 16).padding(.vertical, 24)
    }

    /// Tab 底部：瀑布流自动加载哨兵 / 加载中 / 分页错误重试 / 末页提示。
    /// 分页出错时暂停自动触发（行 onAppear 查 tabError），只留重试，
    /// 避免网络异常时死循环请求。
    @ViewBuilder
    private func tabFooter(hasMore: Bool, isEmpty: Bool) -> some View {
        if loadingMoreTab {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载更多…")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 16)
        } else if let tabError, !isEmpty {
            HStack(spacing: 10) {
                Text(tabError).font(.footnote).foregroundColor(.secondary)
                Button("重试") { Task { await loadMoreTab() } }
                    .font(.footnote.weight(.semibold))
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
        } else if hasMore && !isEmpty {
            // 底部兜底哨兵：首屏不足一屏或快速甩滑到底时自动补拉
            Color.clear
                .frame(height: 24)
                .onAppear {
                    Task { await loadMoreTab() }
                }
        } else if !isEmpty {
            Text("没有更多了")
                .font(.footnote)
                .foregroundColor(Color.secondary.opacity(0.7))
                .padding(.vertical, 16)
        }
    }

    private func loadTab(force: Bool = false) async {
        // 按 @用户名进入时 uid 先为 0：绝不拿 0 去请求；
        // uid 解析后 .task(id: "\(uid)-\(tab)") 变化会自动重跑本函数。
        guard uid > 0 else { return }
        let currentUID = uid
        let currentTab = tab
        guard currentTab == 1 || currentTab == 2 else {
            tabLoading = false
            return
        }
        if tabLoadedUID != currentUID {
            tabLoadedUID = currentUID
            posts = []; comments = []
            postsPage = 0; commentsPage = 0
            postsHasMore = false; commentsHasMore = false
            tabError = nil
        }
        // 已有缓存数据时切回 Tab 不重拉（下拉/重试走 force）。
        if !force {
            if currentTab == 1 && !posts.isEmpty { tabLoading = false; return }
            if currentTab == 2 && !comments.isEmpty { tabLoading = false; return }
        }
        tabLoading = true
        tabError = nil
        defer { if tab == currentTab && uid == currentUID { tabLoading = false } }
        do {
            if currentTab == 1 {
                let list = try await PostRepository().userPosts(
                    uid: currentUID, tab: "posts", page: 1)
                guard !Task.isCancelled, tab == currentTab, uid == currentUID else { return }
                posts = list; postsPage = 1; postsHasMore = !list.isEmpty
            } else {
                // 评论按接口原始条数 rawCount 判断分页：过滤 #0 主楼后
                // 整页有效评论为空时自动顺延，最多 3 页，避免提前断页。
                var pageNum = 1
                var collected: [PostSummary] = []
                var hasMore = false
                for _ in 0..<3 {
                    let res = try await PostRepository().userCommentsPage(
                        uid: currentUID, page: pageNum)
                    guard !Task.isCancelled, tab == currentTab, uid == currentUID else { return }
                    collected.append(contentsOf: res.items)
                    hasMore = res.rawCount > 0
                    if !collected.isEmpty || !hasMore { break }
                    pageNum += 1
                }
                comments = collected
                commentsPage = pageNum
                commentsHasMore = hasMore
            }
        } catch {
            guard !Task.isCancelled, tab == currentTab, uid == currentUID else { return }
            tabError = error.localizedDescription
        }
    }

    private func loadMoreTab() async {
        guard uid > 0, !loadingMoreTab, !tabLoading else { return }
        let currentUID = uid
        let currentTab = tab
        guard currentTab == 1 || currentTab == 2 else { return }
        let nextPage = (currentTab == 1 ? postsPage : commentsPage) + 1
        guard (currentTab == 1 ? postsHasMore : commentsHasMore) else { return }
        loadingMoreTab = true
        tabError = nil
        defer { loadingMoreTab = false }
        do {
            if currentTab == 1 {
                let list = try await PostRepository().userPosts(
                    uid: currentUID, tab: "posts", page: nextPage)
                guard !Task.isCancelled, tab == currentTab, uid == currentUID else { return }
                // 按行键去重：下一页为空或全是已见行即到底（接口无 hasMore 字段）。
                let seen = Set(posts.map(\.listID))
                let fresh = list.filter { !seen.contains($0.listID) }
                posts.append(contentsOf: fresh)
                postsPage = nextPage
                postsHasMore = !fresh.isEmpty
            } else {
                // 评论按 rawCount 判断分页，整页被 #0 主楼过滤为空时
                // 自动顺延，最多 3 页。
                var pageNum = nextPage
                var seen = Set(comments.map(\.listID))
                var addedAny = false
                var hasMore = false
                for _ in 0..<3 {
                    let res = try await PostRepository().userCommentsPage(
                        uid: currentUID, page: pageNum)
                    guard !Task.isCancelled, tab == currentTab, uid == currentUID else { return }
                    let fresh = res.items.filter { seen.insert($0.listID).inserted }
                    if !fresh.isEmpty {
                        comments.append(contentsOf: fresh)
                        addedAny = true
                    }
                    hasMore = res.rawCount > 0
                    if addedAny || !hasMore { break }
                    pageNum += 1
                }
                commentsPage = pageNum
                commentsHasMore = hasMore
            }
        } catch {
            guard !Task.isCancelled, tab == currentTab, uid == currentUID else { return }
            tabError = error.localizedDescription
        }
    }
}
