import SwiftUI
import WebKit
import PhotosUI

// MARK: - Login web view with auto detection
//
// Ported from NS Connect (tyrad/nodeseek, MIT)
// Features/Accounts/AddAccountWebViewController.swift:
//   - Isolated nonPersistent() data store; only Cloudflare cookies are
//     injected, never the current account's session, so a stale login
//     can neither fake success nor be polluted by cancelling.
//   - Poll every 1s (and on didFinish): when the page is not loading and
//     is on the NodeSeek host, read the page HTML WITH the captured
//     window.__config__ appended (NodeSeekPageScripts.
//     outerHTMLWithCapturedConfig) and parse the account from it
//     (user card / temp-script / captured config). Logged-in user found
//     -> extract account-session cookies -> close and sync.
// Our previous probe read plain outerHTML: after email-code login the
// site lands on the home list whose mobile header has no user card and
// no /space/ link, and __config__.user was never captured, so success
// was never recognised and the sheet stayed open on the logged-in page.
// Switching to 邮箱登录 cannot bounce back: no logged-in user parses
// out of a login form page.
struct LoginWebView: UIViewRepresentable {
    var onSuccess: () -> Void
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = NSConfig.userAgent
        wv.navigationDelegate = context.coordinator
        context.coordinator.webView = wv
        context.coordinator.begin(onSuccess: onSuccess)
        return wv
    }
    func updateUIView(_ wv: WKWebView, context: Context) {}
    func dismantleUIView(_ wv: WKWebView, coordinator: Coordinator) { coordinator.stop() }
    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var webView: WKWebView?
        private var timer: Timer?
        private var done = false
        private var checking = false
        private var finishing = false
        private var beginTask: Task<Void, Never>?
        private var checkTask: Task<Void, Never>?
        private var retryTask: Task<Void, Never>?
        private var navFailures = 0

        // NodeSeekPageScripts.outerHTMLWithCapturedConfig (NS Connect):
        // plain outerHTML misses window.__config__.user, which is where
        // the logged-in account lives on the mobile home page.
        private static let capturedConfigScript = """
        (() => {
          const html = document.documentElement.outerHTML;
          try {
            if (!window.__config__) { return html; }
            const json = JSON.stringify(window.__config__).replace(/</g, '\\u003c');
            return html + '\\n<script id="nodeseek-captured-config" type="application/json">' + json + '</' + 'script>';
          } catch (error) { return html; }
        })()
        """

        func begin(onSuccess: @escaping () -> Void) {
            beginTask = Task { @MainActor in
                guard let wv = webView, !done else { return }
                // Inject only Cloudflare cookies from the shared store.
                let store = wv.configuration.websiteDataStore.httpCookieStore
                for c in await WebCookieSync.pullFromWebView()
                where NSCookieClass.isCloudflare(name: c.name) {
                    await store.setCookie(c)
                }
                guard !done, !Task.isCancelled else { return }
                wv.load(URLRequest(url: URL(string: NSConfig.loginURL)!))
                timer?.invalidate()
                timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    guard let self, !self.done, let wv = self.webView else { return }
                    self.checkTask = Task { @MainActor in
                        await self.checkLoginStatus(wv, onSuccess: onSuccess)
                    }
                }
            }
        }
        /// 关闭/销毁时置 done 并取消全部在途任务，定时器与回调不再残留；
        /// 正在 finish 的那次检查不取消（它要完成落盘与 onSuccess）。
        func stop() {
            done = true
            timer?.invalidate(); timer = nil
            beginTask?.cancel(); beginTask = nil
            retryTask?.cancel(); retryTask = nil
            if !finishing { checkTask?.cancel() }
            checkTask = nil
        }

        @MainActor private func checkLoginStatus(_ wv: WKWebView,
                                                 onSuccess: @escaping () -> Void) async {
            guard !done, !checking, !wv.isLoading,
                  let url = wv.url, url.scheme == "https",
                  let host = url.host, NSConfig.isNodeSeekDomain(host) else { return }
            checking = true
            defer { checking = false }
            guard let html = (try? await wv.evaluateJavaScript(Self.capturedConfigScript)) as? String,
                  !html.isEmpty, !done, !Task.isCancelled,
                  let user = HTMLParse.parseCurrentUser(html) else { return }
            let cookies = await wv.configuration.websiteDataStore.httpCookieStore.allCookies()
                .filter { NSConfig.isNodeSeekDomain($0.domain) }
            guard !done, !Task.isCancelled,
                  cookies.contains(where: { NSCookieClass.isAccountSession($0) }) else { return }
            await finish(cookies: cookies, user: user, onSuccess: onSuccess)
        }

        @MainActor private func finish(cookies: [HTTPCookie], user: NSUser,
                                       onSuccess: @escaping () -> Void) async {
            guard !done else { return }
            done = true; finishing = true
            timer?.invalidate(); timer = nil
            beginTask?.cancel(); beginTask = nil
            retryTask?.cancel(); retryTask = nil
            SessionStore.shared.mergeCookies(cookies, accountID: "\(user.uid)",
                                             name: user.name, uid: user.uid)
            if let fresh = try? await PostRepository().currentUser() {
                SessionStore.shared.setCurrentUser(fresh)
            } else {
                SessionStore.shared.setCurrentUser(user)
            }
            SessionStore.shared.sessionExpired = false
            // Keep the shared web view in sync for hidden-page fallback.
            await WebCookieSync.pushToWebView(SessionStore.shared.currentCookies)
            onSuccess()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            navFailures = 0
            // Poll timer covers this too; didFinish just makes it snappier.
        }
        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            handleNavFailure(webView, error)
        }
        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            handleNavFailure(webView, error)
        }
        /// 导航失败（建连失败/中断）：有限次自动重载登录页，
        /// 不无限重试；用户取消类错误忽略，关闭后 done 拦截。
        private func handleNavFailure(_ webView: WKWebView, _ error: Error) {
            guard !done else { return }
            if (error as? URLError)?.code == .cancelled { return }
            guard navFailures < 2 else { return }
            navFailures += 1
            retryTask?.cancel()
            retryTask = Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !self.done, !Task.isCancelled,
                      let webView else { return }
                webView.load(URLRequest(url: URL(string: NSConfig.loginURL)!))
            }
        }
    }
}

struct LoginSheet: View {
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            LoginWebView { dismiss() }
                .navigationTitle("登录 NodeSeek").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() } } }
                .safeAreaInset(edge: .bottom) {
                    Text("在网页中完成登录（含 Cloudflare 验证），成功后自动同步并关闭")
                        .font(.footnote).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity).padding(10).background(.ultraThinMaterial)
                }
        }
    }
}

// MARK: - Me（截图版式：头部/数据行/介绍/八宫格/设置列表，ScrollView 分区）
struct ProfileView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var session: SessionStore
    @EnvironmentObject var local: LocalStore
    @State private var showLogin = false
    @State private var toast: String?
    @State private var showInvite = false
    @State private var showNodeImageAuth = false
    @State private var nodeImageAuthorized = NodeImageKey.isAuthorized
    @State private var checkingIn = false
    @State private var checkedToday = false
    @State private var showLogoutConfirm = false

    private var user: NSUser? { session.currentUser }
    private var loggedIn: Bool { user != nil && session.isLoggedIn }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    headerSection
                    separator
                    introSection
                    separator
                    gridSection
                    separator
                    settingsSection
                    if loggedIn || user != nil {
                        separator
                        section {
                            Button(role: .destructive) {
                                showLogoutConfirm = true
                            } label: {
                                Text("退出登录")
                                    .font(settings.font(15, weight: .medium))
                                    .foregroundColor(.red)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Color.clear.frame(height: 110 - AppSettings.bottomBarDownShift)
                }
            }
            .background(activeTheme.id == .liquid && !settings.hasCustomPageBackground
                        ? activeTheme.separatorColor
                        : activeTheme.pageBackground)
            // 顶栏标题是用户名，未登录显示「我的」
            .navigationTitle(user?.displayName ?? settings.t("我的"))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showLogin) { LoginSheet() }
            .sheet(isPresented: $showNodeImageAuth) {
                NodeImageAuthSheet { nodeImageAuthorized = true }
            }
            .sheet(isPresented: $showInvite) {
                InviteView()
            }
            .alert("退出登录", isPresented: $showLogoutConfirm) {
                Button("取消", role: .cancel) {}
                Button("退出登录", role: .destructive) {
                    session.logout()
                    checkedToday = false
                    checkingIn = false
                    showToast("已退出登录")
                }
            } message: {
                Text("确定退出当前账号？退出后可随时重新登录。")
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast).font(.footnote)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial).cornerRadius(20)
                        .padding(.bottom, AppSettings.bottomBarBottomInset + settings.bottomBarH + 46 - AppSettings.deviceSafeBottom)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: toast)
            .task(id: session.currentID) {
                // 切号/添加账号后重置上一账号状态并重拉资料与签到态，
                // 不把旧账号的已签到/图床授权带到新账号。
                checkedToday = false
                checkingIn = false
                nodeImageAuthorized = NodeImageKey.isAuthorized
                await refreshUser()
                guard !Task.isCancelled else { return }
                await refreshCheckInState()
            }
            .refreshable { await refreshUser() }
            .scrollBounceBehavior(.always)
        }
    }

    private var activeTheme: AppTheme {
        settings.resolvedTheme(dark: scheme == .dark)
    }

    private var separator: some View {
        let isCard = activeTheme.listLayout != .flush
        return (isCard ? Color.clear : activeTheme.separatorColor)
            .frame(height: isCard ? 10 : 8)
    }
    private func section<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let theme = activeTheme
        let isCard = theme.listLayout != .flush
        return VStack(spacing: 0) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .themedSurface(cornerRadius: theme.cardCornerRadius, useOuterPadding: isCard)
    }

    // MARK: 头部：大头像+用户名+Lv徽标+UID/加入天数+齿轮，下方数据行
    private var headerSection: some View {
        section {
            if let u = user {
                HStack(spacing: 12) {
                    NavigationLink { UserProfileView(uid: u.uid, name: u.displayName) } label: {
                        AvatarView(uid: u.uid, pageURL: u.avatarURL, size: 52, name: u.displayName)
                    }.buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            NavigationLink { UserProfileView(uid: u.uid, name: u.displayName) } label: {
                                Text(u.displayName)
                                    .font(settings.font(17, weight: .bold))
                                    .foregroundColor(.primary).lineLimit(1)
                            }.buttonStyle(.plain)
                            // 点自己的等级徽标 → 今日进度页
                            NavigationLink { LevelProgressView(user: u) } label: {
                                LevelBadge(level: u.level ?? 0)
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            RoleBadges(roles: u.roles ?? [])
                        }
                        NavigationLink { UserProfileView(uid: u.uid, name: u.displayName) } label: {
                            Text(verbatim: metaLine(u)).font(.footnote).foregroundColor(.secondary)
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                    NavigationLink { EditProfileView(user: u) { Task { await refreshUser() } } } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 18)).foregroundColor(.secondary)
                            .frame(width: 34, height: 34).contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, 16).padding(.top, 12)
                statsRow(u)
            } else {
                Button { showLogin = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.system(size: 38)).foregroundColor(settings.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(settings.t("登录")).font(settings.font(16, weight: .semibold))
                            Text(session.sessionExpired ? "登录已过期，点击重新登录" : "登录后可发帖、回复、私信")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote).foregroundColor(.secondary)
                    }.foregroundColor(.primary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
    }
    private func metaLine(_ u: NSUser) -> String {
        var parts = ["UID \(u.uid)"]
        if let d = u.joinedDays { parts.append("加入 \(d) 天") }
        return parts.joined(separator: " · ")
    }
    @ViewBuilder private func statsRow(_ u: NSUser) -> some View {
        // 四个数字各自可点：鸡腿→流水，星辰→记录，主题帖→我的帖子，评论→我的评论
        HStack(spacing: 18) {
            statLink(u.coin, "鸡腿") { CreditListView() }
            statLink(u.stardust, "星辰") { StardustListView(uid: u.uid) }
            statLink(u.postCount, "主题帖") { MyContentListView(uid: u.uid, tab: "posts", title: "主题帖") }
            statLink(u.commentCount, "评论") { MyContentListView(uid: u.uid, tab: "comments", title: "评论") }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 12)
    }
    @ViewBuilder private func statLink<Dest: View>(_ value: Int?, _ label: String,
                                                   @ViewBuilder dest: () -> Dest) -> some View {
        // 数据行常显：值为 0 显示 0，数据未到也占位显示 0 不整行消失，
        // 刷新后换成真实值（入口照旧可点）。
        NavigationLink { dest() } label: {
            HStack(spacing: 4) {
                Text(verbatim: String(value ?? 0)).font(settings.font(15, weight: .bold)).foregroundColor(.primary)
                Text(label).font(.footnote).foregroundColor(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    // MARK: 介绍
    private var introSection: some View {
        section {
            VStack(alignment: .leading, spacing: 4) {
                Text("介绍").font(settings.font(14, weight: .semibold))
                if let bio = user?.bio, !bio.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(bio).font(settings.font(13.5)).foregroundColor(.secondary)
                } else if user != nil {
                    Text("你还没有填写介绍，去「我的设置」里写点什么吧")
                        .font(settings.font(13.5)).foregroundColor(.secondary)
                } else {
                    Text("登录后这里显示你的介绍")
                        .font(settings.font(13.5)).foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }

    // MARK: 八宫格
    private var gridSection: some View {
        section {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 14) {
                Button { requireLogin { Task { await checkIn() } } } label: {
                    gridCell("calendar.badge.checkmark", checkedToday ? "已签到" : "签到", .orange)
                }.buttonStyle(.plain).disabled(checkingIn)
                gridLink("hand.raised", "屏蔽", .orange) { BlockedListView() }
                gridLink("star", "收藏", .yellow) { FavoritesView() }
                gridLink("gift", "抽奖", .red) {
                    SiteWebPageView(title: "抽奖", url: URL(string: NSConfig.base + "/lucky")!)
                }
                gridLink("person.badge.plus", "关注", .green) { ConnectionsView(kind: "follow") }
                gridLink("heart", "粉丝", .red) { ConnectionsView(kind: "fans") }
                gridLink("envelope", "邮箱", .teal) { MailboxView() }
                gridLink("photo.on.rectangle", "图床", .purple) { NodeImageManageView() }
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
        }
    }
    private func gridCell(_ icon: String, _ title: String, _ color: Color) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 18)).foregroundColor(color)
                .frame(width: 42, height: 42)
                .background(color.opacity(0.13)).clipShape(Circle())
            Text(title).font(settings.font(12)).foregroundColor(.primary)
        }
        .frame(maxWidth: .infinity).contentShape(Rectangle())
    }
    @ViewBuilder private func gridLink<Dest: View>(_ icon: String, _ title: String,
                                                   _ color: Color,
                                                   @ViewBuilder dest: () -> Dest) -> some View {
        if loggedIn {
            NavigationLink { dest() } label: { gridCell(icon, title, color) }.buttonStyle(.plain)
        } else {
            Button { showLogin = true } label: { gridCell(icon, title, color) }.buttonStyle(.plain)
        }
    }
    private func requireLogin(_ action: () -> Void) {
        if loggedIn { action() } else { showLogin = true }
    }

    // MARK: 设置列表（彩色浅底小图标+名称+右侧值/开关）
    private var settingsSection: some View {
        section {
            NavigationLink { ThemeSettingsView() } label: {
                HStack(spacing: 12) {
                    rowIcon("paintpalette.fill", settings.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("外观与主题").foregroundColor(.primary)
                        Text("\(settings.themeID.name) · \(settings.feedTemplate.name)")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 3) {
                        ForEach(Array(settings.themeID.previewColors.enumerated()), id: \.offset) { _, c in
                            Circle().fill(c)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
                        }
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 16).padding(.vertical, 9)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            rowDivider
            NavigationLink { CategoryManageView() } label: {
                HStack(spacing: 12) {
                    rowIcon("line.3.horizontal.decrease.circle.fill", .indigo)
                    Text("板块排序与隐藏").foregroundColor(.primary)
                    Spacer()
                    let hiddenCount = settings.hiddenCategorySet.count
                    Text(hiddenCount > 0 ? "已隐藏 \(hiddenCount) 个" : "全部显示")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 16).padding(.vertical, 9)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            rowDivider
            NavigationLink { HomeFloatingButtonsSettingsView() } label: {
                HStack(spacing: 12) {
                    rowIcon("circle.grid.2x2.fill", .blue)
                    Text("首页悬浮按钮").foregroundColor(.primary)
                    Spacer()
                    let count = [settings.showRefreshButton, settings.showSortButton,
                                 settings.showNewPostButton].filter { $0 }.count
                    Text("显示 \(count)/3")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 16).padding(.vertical, 9)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            rowDivider
            settingPicker("链接打开方式", icon: "safari.fill", color: .blue,
                          selection: $settings.linkOpenMode,
                          options: [("inApp", "内置 Safari"), ("system", "系统浏览器")],
                          subtitle: "点击帖子或评论内的外部链接时使用")
            rowDivider
            settingPicker("评论浏览方式", icon: "text.justify.left", color: .brown,
                          selection: $settings.commentMode,
                          options: [("scroll", "连续滚动"), ("page", "翻页")],
                          subtitle: "滚到底自动加载下一页")
            rowDivider
            settingPicker("长图展示方式", icon: "photo.stack.fill", color: .cyan,
                          selection: $settings.longImageMode,
                          options: [
                              (LongImageMode.square.rawValue, "方形遮罩"),
                              (LongImageMode.thumb.rawValue, "缩略小图"),
                              (LongImageMode.full.rawValue, "原图直出")
                          ],
                          subtitle: "帖子和评论中的竖向长图显示样式")
            rowDivider
            settingToggle("自动展开楼中楼", icon: "rectangle.expand.vertical", color: .blue,
                          isOn: $settings.autoExpand)
            rowDivider
            settingToggle("显示签名", icon: "signature", color: .purple,
                          isOn: $settings.showSignature, subtitle: "楼层下方显示作者的签名")
            rowDivider
            settingToggle("帖子翻译", icon: "character.bubble.fill", color: .green,
                          isOn: $settings.translateEnabled, subtitle: "在帖子顶栏显示翻译按钮")
            rowDivider
            settingPicker("界面语言", icon: "globe", color: .teal,
                          selection: $settings.language,
                          options: [("system", "跟随系统"), ("zh-Hans", "简体中文"),
                                    ("zh-Hant", "繁體中文"), ("en", "English")],
                          subtitle: "覆盖主要界面文案，帖子内容不变")
            rowDivider
            settingToggle("自动签到", icon: "calendar.badge.checkmark", color: .orange,
                          isOn: $settings.autoCheckIn, subtitle: "每天打开 app 自动签到领鸡腿")
            rowDivider
            settingToggle("夜间免打扰", icon: "moon.zzz.fill", color: .indigo,
                          isOn: $settings.dnd, subtitle: "23:00–07:00 不推送本地通知")
            rowDivider
            navRow("邀请好友", icon: "person.2.fill", color: .pink) { showInvite = true }
            rowDivider
            NavigationLink { StickerManageView() } label: {
                rowLabel("表情包", icon: "face.smiling.fill", color: .orange, chevron: true)
            }.buttonStyle(.plain)
            rowDivider
            NavigationLink { NotifySettingsView() } label: {
                rowLabel("通知提醒", icon: "bell.fill", color: .purple, chevron: true)
            }.buttonStyle(.plain)
            rowDivider
            NavigationLink { KeywordBlockSettingsView() } label: {
                rowLabel(
                    "关键词屏蔽",
                    icon: "line.3.horizontal.decrease.circle.fill",
                    color: .red,
                    subtitle: settings.blockedKeywordsEnabled
                        && !settings.blockedKeywords.isEmpty
                        ? "已启用 \(settings.blockedKeywords.count) 个关键词"
                        : "按标题关键词自动隐藏帖子",
                    chevron: true
                )
            }.buttonStyle(.plain)
            rowDivider
            NavigationLink { RulingRecordsView() } label: {
                rowLabel(
                    "管理记录",
                    icon: "shield.lefthalf.filled",
                    color: .indigo,
                    subtitle: "查看论坛公开管理与处罚记录",
                    chevron: true
                )
            }.buttonStyle(.plain)
            rowDivider
            navRow("清理图片缓存（含头像）", icon: "trash", color: .gray) {
                Task { await ImageLoader.shared.clearDisk(); showToast("图片与头像缓存已清理") }
            }
            rowDivider
            HStack(spacing: 12) {
                rowIcon("photo.on.rectangle.angled", .teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("NodeImage 图床")
                    Text(nodeImageAuthorized ? "已授权，发帖/回复可直接传图" : "未授权，传图前需用 NodeSeek 账号授权")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Spacer()
                if nodeImageAuthorized {
                    Button("取消授权", role: .destructive) {
                        NodeImageKey.clear(); nodeImageAuthorized = false
                    }.font(.footnote)
                } else {
                    Button("授权") { showNodeImageAuth = true }.font(.footnote)
                }
            }.padding(.horizontal, 16).padding(.vertical, 9)
            rowDivider
            NavigationLink { AccountsView(showLogin: $showLogin) } label: {
                rowLabel("添加账号", icon: "person.badge.plus", color: .blue, chevron: true)
            }.buttonStyle(.plain)
        }
    }
    private var rowDivider: some View { Divider().padding(.leading, 56) }
    private func rowIcon(_ icon: String, _ color: Color) -> some View {
        Image(systemName: icon).font(.system(size: 13.5)).foregroundColor(color)
            .frame(width: 28, height: 28).background(color.opacity(0.13)).cornerRadius(7)
    }
    private func rowLabel(_ title: String, icon: String, color: Color,
                          subtitle: String? = nil, chevron: Bool = false) -> some View {
        HStack(spacing: 12) {
            rowIcon(icon, color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundColor(.primary)
                if let subtitle { Text(subtitle).font(.footnote).foregroundColor(.secondary) }
            }
            Spacer()
            if chevron {
                Image(systemName: "chevron.right").font(.footnote).foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 9).contentShape(Rectangle())
    }
    private func navRow(_ title: String, icon: String, color: Color,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) { rowLabel(title, icon: icon, color: color, chevron: true) }
            .buttonStyle(.plain)
    }
    private func valueLabel(_ text: String) -> some View {
        HStack(spacing: 4) {
            Text(text).foregroundColor(.secondary)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }.contentShape(Rectangle())
    }
    private func settingPicker(_ title: String, icon: String, color: Color,
                               selection: Binding<String>, options: [(String, String)],
                               subtitle: String? = nil) -> some View {
        HStack(spacing: 12) {
            rowIcon(icon, color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle { Text(subtitle).font(.footnote).foregroundColor(.secondary) }
            }
            Spacer()
            Menu {
                ForEach(options, id: \.0) { opt in
                    Button { selection.wrappedValue = opt.0 } label: {
                        if selection.wrappedValue == opt.0 { Label(opt.1, systemImage: "checkmark") }
                        else { Text(opt.1) }
                    }
                }
            } label: {
                valueLabel(options.first { $0.0 == selection.wrappedValue }?.1 ?? "")
            }
        }.padding(.horizontal, 16).padding(.vertical, 9)
    }
    private func settingToggle(_ title: String, icon: String, color: Color,
                               isOn: Binding<Bool>, subtitle: String? = nil) -> some View {
        HStack(spacing: 12) {
            rowIcon(icon, color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle { Text(subtitle).font(.footnote).foregroundColor(.secondary) }
            }
            Spacer()
            Toggle("", isOn: isOn).labelsHidden().tint(settings.accent)
        }.padding(.horizontal, 16).padding(.vertical, 9)
    }

    private func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if toast == text { toast = nil }
        }
    }
    private func checkIn() async {
        if checkedToday { showToast("今日已签到"); return }
        checkingIn = true; defer { checkingIn = false }
        do {
            showToast(try await ActionRepository().checkIn())
            checkedToday = true
            if let uid = user?.uid { AutoCheckIn.markDone(uid: uid) }
            await refreshUser()
        } catch { showToast("签到失败：\(error.localizedDescription)") }
    }
    private func refreshCheckInState() async {
        guard loggedIn else { return }
        let targetID = session.currentID
        if let uid = user?.uid, AutoCheckIn.isDoneToday(uid: uid) {
            checkedToday = true; return
        }
        if let status = try? await ActionRepository().checkInStatus() {
            guard session.currentID == targetID else { return }
            checkedToday = status.checked
            if status.checked, let uid = user?.uid { AutoCheckIn.markDone(uid: uid) }
        }
    }
    private func refreshUser() async {
        guard session.isLoggedIn || session.currentUser != nil else { return }
        let targetID = session.currentID
        if let u = try? await PostRepository().currentUser() {
            // 拉取期间又切了号：旧账号资料不回写到新账号。
            guard session.currentID == targetID else { return }
            session.setCurrentUser(u); session.sessionExpired = false
        } else if session.currentUser != nil, session.currentID == targetID {
            session.sessionExpired = true
        }
    }
}

// MARK: - 邀请好友（鸡腿兑换邀请码）
// 原站规则：1000 鸡腿或 200 星辰兑换一个邀请码，在「邀请好友」
// 功能区（/invite）兑换；邀请码生成后只显示一次、站点不保留可读
// 历史。NS Connect 无此功能；Nodyssey 的做法是原生页显示价格与
// 鸡腿余额、确认后打开原站 /invite 完成兑换（站点侧扣费），
// 不编造兑换接口。本页照此：余额真实读取，确认弹窗明示扣费，
// 兑换在已登录内嵌页完成，邀请码在该页长按复制。
struct InviteView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @Environment(\.dismiss) var dismiss
    @State private var coin: Int?
    @State private var stardust: Int?
    @State private var confirming = false
    @State private var goRedeem = false

    var body: some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 26)).foregroundColor(.pink)
                        Text("用鸡腿或星辰兑换论坛邀请码，邀请朋友加入 NodeSeek。")
                            .font(settings.font(15)).foregroundColor(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        priceRow(icon: "🍗", title: "1000 鸡腿兑换 1 个邀请码",
                                 balance: coin.map { "当前鸡腿余额 \($0)" })
                        Divider()
                        priceRow(icon: "✨", title: "200 星辰兑换 1 个邀请码",
                                 balance: stardust.map { "当前星辰余额 \($0)" })
                    }
                    .padding(16)
                    .background(theme.surfaceBackground).cornerRadius(16)
                    Button {
                        confirming = true
                    } label: {
                        Text("兑换邀请码")
                            .font(settings.font(16, weight: .semibold))
                            .frame(maxWidth: .infinity).padding(.vertical, 13)
                            .background(settings.accent).foregroundColor(.white)
                            .cornerRadius(12)
                    }
                    Text("兑换在原站「邀请好友」页面完成并扣费；邀请码生成后只显示一次，请及时长按复制保存，站点不保留历史记录。余额不足或账号需重新登录/开启二验时，页面会给出提示。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                .padding(16)
            }
            .background(theme.id == .liquid && !settings.hasCustomPageBackground
                        ? theme.separatorColor : theme.pageBackground)
            .navigationTitle("邀请好友").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("确认兑换邀请码？", isPresented: $confirming) {
                Button("取消", role: .cancel) {}
                Button("去兑换") { goRedeem = true }
            } message: {
                Text(coin.map { "将打开原站兑换页，兑换 1 个邀请码扣 1000 鸡腿（或 200 星辰）。你当前鸡腿余额 \($0)。" }
                     ?? "将打开原站兑换页，兑换 1 个邀请码扣 1000 鸡腿（或 200 星辰）。")
            }
            .navigationDestination(isPresented: $goRedeem) {
                SiteWebPageView(title: "邀请好友",
                                url: URL(string: NSConfig.base + "/invite")!)
            }
            .task {
                coin = session.currentUser?.coin
                stardust = session.currentUser?.stardust
                if let u = try? await PostRepository().currentUser() {
                    coin = u.coin ?? coin
                    stardust = u.stardust ?? stardust
                }
            }
        }
    }
    private func priceRow(icon: String, title: String, balance: String?) -> some View {
        HStack(spacing: 12) {
            Text(icon).font(.system(size: 20))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(settings.font(15, weight: .medium))
                if let balance {
                    Text(verbatim: balance).font(.footnote).foregroundColor(.secondary)
                }
            }
            Spacer()
        }
    }
}

// MARK: - 站点页面（已登录 WKWebView，抽奖 /lucky 等原生无接口的页面）
struct SiteWebView: UIViewRepresentable {
    var url: URL
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        // 站内页面 window.open 新窗口同样要在同一视图打开，
        // 否则被弹窗拦截（邀请/抽奖等页面）。
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = NSConfig.userAgent
        wv.uiDelegate = context.coordinator
        wv.navigationDelegate = context.coordinator
        Task { @MainActor in
            await WebCookieSync.pushToWebView(SessionStore.shared.currentCookies)
            wv.load(URLRequest(url: url))
        }
        return wv
    }
    func updateUIView(_ wv: WKWebView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private var popupWebView: WKWebView?
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard navigationAction.targetFrame == nil else { return nil }
            let popup = WKWebView(frame: .zero, configuration: configuration)
            popup.customUserAgent = NSConfig.userAgent
            popup.navigationDelegate = self
            popup.uiDelegate = self
            popup.translatesAutoresizingMaskIntoConstraints = false
            popupWebView?.removeFromSuperview()
            popupWebView = popup
            if let host = webView.superview ?? Optional(webView) {
                host.addSubview(popup)
                NSLayoutConstraint.activate([
                    popup.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                    popup.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                    popup.topAnchor.constraint(equalTo: host.topAnchor),
                    popup.bottomAnchor.constraint(equalTo: host.bottomAnchor),
                ])
            }
            return popup
        }
        /// 站内文件/附件下载：Content-Disposition: attachment 或
        /// WKWebView 无法渲染的 MIME 不再停在空白页，转交系统
        /// 浏览器/下载器打开。
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            let http = navigationResponse.response as? HTTPURLResponse
            let disposition = (http?.value(
                forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
            let isAttachment = disposition.contains("attachment")
            if !navigationResponse.canShowMIMEType || isAttachment,
               let url = navigationResponse.response.url {
                decisionHandler(.cancel)
                Task { @MainActor in
                    UIApplication.shared.open(url)
                }
                return
            }
            decisionHandler(.allow)
        }
        func webViewDidClose(_ webView: WKWebView) {
            guard webView === popupWebView else { return }
            popupWebView?.removeFromSuperview()
            popupWebView = nil
        }
    }
}
struct SiteWebPageView: View {
    var title: String
    var url: URL
    var body: some View {
        SiteWebView(url: url)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .hidesBottomBar()
            .glassBackButton()
    }
}

// MARK: - 屏蔽名单
struct BlockedListView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var members: [BlockedMember] = []
    @State private var loading = false
    @State private var error: String?
    @State private var showAdd = false
    @State private var newName = ""
    @State private var toast: String?
    var body: some View {
        List {
            if loading { HStack { Spacer(); ProgressView(); Spacer() } }
            if let error { Text(error).font(.footnote).foregroundColor(.secondary) }
            ForEach(members) { m in
                NavigationLink { UserProfileView(uid: m.id, name: m.displayName) } label: {
                    HStack(spacing: 12) {
                        AvatarView(uid: m.id, pageURL: nil, size: 40, name: m.displayName)
                        Text(m.displayName)
                    }
                }
                .swipeActions {
                    Button("解除屏蔽", role: .destructive) { Task { await unblock(m) } }
                }
            }
            if members.isEmpty && !loading && error == nil {
                Text("屏蔽名单为空").foregroundColor(.secondary)
            }
        }
        .navigationTitle("屏蔽").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                NavigationLink {
                    KeywordBlockSettingsView()
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel("关键词屏蔽")
                Button { showAdd = true } label: { Image(systemName: "plus") }
            }
        }
        .alert("添加屏蔽", isPresented: $showAdd) {
            TextField("对方用户名", text: $newName)
            Button("取消", role: .cancel) { newName = "" }
            Button("屏蔽", role: .destructive) { Task { await add() } }
        } message: { Text("屏蔽后帖子列表与评论区会隐藏对方内容") }
        .alert("提示", isPresented: Binding(get: { toast != nil },
                                              set: { if !$0 { toast = nil } })) {
            Button("好") { toast = nil }
        }
            message: { Text(toast ?? "") }
        .task { await load() }
        .refreshable { await load() }
        .scrollBounceBehavior(.always)
    }
    private func load() async {
        loading = true; defer { loading = false }
        do { members = try await PostRepository().blockedMembers(); error = nil }
        catch { self.error = "加载失败：\(error.localizedDescription)" }
    }
    private func add() async {
        let name = newName.trimmingCharacters(in: .whitespaces)
        newName = ""
        guard !name.isEmpty else { return }
        do { try await PostRepository().blockMember(name: name); toast = "已屏蔽 \(name)"; await load() }
        catch { toast = "屏蔽失败：\(error.localizedDescription)" }
    }
    private func unblock(_ m: BlockedMember) async {
        do {
            try await PostRepository().unblockMember(uid: m.id)
            members.removeAll { $0.id == m.id }
            toast = "已解除屏蔽 \(m.displayName)"
        } catch { toast = "解除失败：\(error.localizedDescription)" }
    }
}


// MARK: - 关键词屏蔽管理
struct KeywordBlockSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var inputText = ""
    @State private var showClearConfirm = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        List {
            Section {
                Toggle("开启关键词屏蔽", isOn: $settings.blockedKeywordsEnabled)
                    .tint(settings.accent)
                Toggle("同时过滤置顶帖",
                       isOn: $settings.blockedKeywordsIncludePinned)
                    .tint(settings.accent)
                    .disabled(!settings.blockedKeywordsEnabled)
                Toggle("同时过滤搜索与热榜",
                       isOn: $settings.blockedKeywordsIncludeSearch)
                    .tint(settings.accent)
                    .disabled(!settings.blockedKeywordsEnabled)
            } footer: {
                Text("帖子标题包含任一关键词时自动隐藏（不区分大小写），即时生效且不影响论坛原数据。")
            }

            Section {
                HStack(spacing: 10) {
                    TextField("输入关键词（可用逗号分隔多个）", text: $inputText)
                        .focused($inputFocused)
                        .submitLabel(.done)
                        .onSubmit { addKeywords() }
                    Button("添加") { addKeywords() }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            inputText
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .isEmpty
                                ? Color.gray.opacity(0.35)
                                : settings.accent,
                            in: Capsule()
                        )
                        .buttonStyle(.plain)
                        .disabled(inputText
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .isEmpty)
                }
            } header: {
                Text("添加关键词")
            }

            Section {
                if settings.blockedKeywords.isEmpty {
                    Text("暂无屏蔽关键词")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(settings.blockedKeywords, id: \.self) { kw in
                        HStack {
                            Image(systemName: "nosign")
                                .font(.system(size: 13))
                                .foregroundColor(Color.red.opacity(0.85))
                            Text(kw)
                                .foregroundColor(settings.blockedKeywordsEnabled
                                                 ? Color.primary
                                                 : Color.secondary)
                            Spacer()
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("删除", role: .destructive) {
                                withAnimation {
                                    settings.removeBlockedKeyword(kw)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        settings.removeBlockedKeywords(at: offsets)
                    }
                }
            } header: {
                HStack {
                    Text("已屏蔽列表（\(settings.blockedKeywords.count)）")
                    Spacer()
                    if !settings.blockedKeywords.isEmpty {
                        Button("全部清空", role: .destructive) {
                            showClearConfirm = true
                        }
                        .font(.caption)
                    }
                }
            }
        }
        .navigationTitle("关键词屏蔽")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .confirmationDialog("清空全部屏蔽关键词？",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("全部清空", role: .destructive) {
                withAnimation { settings.clearBlockedKeywords() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空后被隐藏的帖子会立即恢复显示。")
        }
    }

    private func addKeywords() {
        let added = settings.addBlockedKeywords(from: inputText)
        if added > 0 {
            inputText = ""
            inputFocused = false
        }
    }
}

// MARK: - 论坛管理记录
struct RulingRecordsView: View {
    /// 红标跳转带入的用户名：预填筛选并自动向后检索（1.5）。
    var initialQuery: String = ""
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var records: [RulingRecord] = []
    @State private var page = 1
    @State private var total = 0
    @State private var loading = false
    @State private var ended = false
    @State private var error: String?
    @State private var filterText: String
    @State private var autoSearching = false
    @State private var showWebFallback = false

    init(initialQuery: String = "") {
        self.initialQuery = initialQuery
        _filterText = State(initialValue: initialQuery)
    }

    private let rulingWebURL = URL(string: NSConfig.base + "/ruling")!

    private var filteredRecords: [RulingRecord] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return records }
        return records.filter {
            $0.id.localizedCaseInsensitiveContains(q)
                || $0.targetName.localizedCaseInsensitiveContains(q)
                || $0.adminName.localizedCaseInsensitiveContains(q)
                || $0.actionSummary.localizedCaseInsensitiveContains(q)
                || $0.reason.localizedCaseInsensitiveContains(q)
        }
    }

    private var cardBackground: Color {
        settings.resolvedTheme(dark: colorScheme == .dark).surfaceBackground
    }

    var body: some View {
        Group {
            if !session.isLoggedIn {
                VStack(spacing: 14) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 38))
                        .foregroundColor(.secondary)
                    Text("查看管理记录需要先登录 NodeSeek 账号")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    NavigationLink {
                        SiteWebPageView(title: "管理记录", url: rulingWebURL)
                    } label: {
                        Text("打开网页版查看")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(settings.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if let error, records.isEmpty {
                            VStack(spacing: 10) {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                HStack(spacing: 12) {
                                    Button("重试") {
                                        Task { await load(reset: true) }
                                    }
                                    .buttonStyle(.bordered)
                                    Button("打开网页版") {
                                        showWebFallback = true
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(settings.accent)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                        }

                        if let error, !records.isEmpty {
                            HStack(spacing: 10) {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundColor(.red)
                                    .lineLimit(2)
                                Spacer(minLength: 4)
                                Button("重试") { Task { await load(reset: true) } }
                                    .font(.footnote.weight(.semibold))
                            }
                            .padding(.horizontal, 2)
                        }

                        if !initialQuery.isEmpty && filteredRecords.isEmpty
                            && !records.isEmpty {
                            rulingSearchStatus
                        } else if filteredRecords.isEmpty && !records.isEmpty {
                            Text("没有匹配「\(filterText)」的记录")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 24)
                        }

                        ForEach(filteredRecords) { item in
                            rulingCard(item)
                                .onAppear {
                                    if item.id == records.last?.id {
                                        Task { await loadMore() }
                                    }
                                }
                        }

                        if loading {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                        } else if ended && !records.isEmpty {
                            Text(total > 0 ? "已加载 \(records.count) / \(total) 条" : "没有更多记录了")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .searchable(text: $filterText, placement: .navigationBarDrawer(displayMode: .automatic),
                            prompt: "筛选 ID、用户名、原因或管理员")
                .refreshable { await load(reset: true) }
                .task {
                    if records.isEmpty {
                        await load(reset: true)
                        // 红标带用户名进入：第 1 页未命中自动
                        // 向后检索最多 8 页，命中即停（1.5）。
                        if !initialQuery.isEmpty && filteredRecords.isEmpty {
                            await searchNextPages(limit: 8)
                        }
                    }
                }
            }
        }
        .appPageBackground()
        .navigationTitle("管理记录")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showWebFallback = true
                } label: {
                    Text("网页版")
                        .font(.system(size: 14))
                }
            }
        }
        .navigationDestination(isPresented: $showWebFallback) {
            SiteWebPageView(title: "管理记录（网页版）", url: rulingWebURL)
        }
    }

    // MARK: - 列表卡片 UI
    @ViewBuilder
    private func rulingCard(_ item: RulingRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            rulingCardHeader(item)

            // 2. 处罚理由（存在时以柔和引用条呈现）
            if !item.reason.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: 2.5)
                    Text("原因：\(item.reason)")
                        .font(settings.font(13.5))
                        .foregroundColor(.primary.opacity(0.86))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }

            // 3. 动作胶囊流式换行展示（语义配色，清晰易扫读）
            RulingFlowLayout(spacing: 6) {
                ForEach(item.actions) { act in
                    actionBadge(act)
                }
            }

            Divider()
                .overlay(Color.primary.opacity(0.06))

            rulingCardFooter(item)

        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func rulingCardHeader(_ item: RulingRecord) -> some View {
        // 1. 顶栏：被处理对象 + 记录 ID / 时间
        HStack(alignment: .center, spacing: 8) {
            if let uid = item.targetUID, uid > 0 {
                NavigationLink {
                    UserProfileView(uid: uid, name: item.targetName)
                } label: {
                    HStack(spacing: 8) {
                        AvatarView(uid: uid, pageURL: nil, size: 28, name: item.targetName)
                        Text(item.targetName)
                            .font(settings.font(15, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Text(item.targetName)
                    .font(settings.font(15, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
            }

            targetTypeTag(item)

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Text("#\(item.id)")
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundColor(.secondary.opacity(0.8))
        if !item.timeText.isEmpty {
            Text("·")
                .font(.system(size: 11))
                .foregroundColor(.secondary.opacity(0.5))
            Text(item.timeText)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
    }
            .fixedSize()
        }
    }

    @ViewBuilder
    private func rulingCardFooter(_ item: RulingRecord) -> some View {
        // 4. 底栏：管理员 + 关联帖子跳转
        HStack(alignment: .center) {
            HStack(spacing: 4) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text(item.adminName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let postID = item.postID, postID > 0 {
        NavigationLink {
            PostDetailView(summary: PostSummary(
                id: postID,
                title: "帖子 #\(postID)",
                author: item.targetName,
                authorUID: item.targetUID,
                avatarURL: nil,
                level: nil,
                timeText: item.timeText,
                category: "",
                views: 0,
                comments: 0
            ))
        } label: {
            HStack(spacing: 3) {
                let label = (item.targetType == .comment && item.floor != nil)
                    ? "查看帖子 #\(postID) · #\(item.floor!)楼"
                    : "查看关联帖子 #\(postID)"
                Text(label)
                    .font(.system(size: 12.5, weight: .medium))
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundColor(settings.accent)
        }
        .buttonStyle(.plain)
    }
        }
    }

    @ViewBuilder
    private func targetTypeTag(_ item: RulingRecord) -> some View {
        let text: String = {
            switch item.targetType {
            case .user: return "账号"
            case .post: return "帖子"
            case .comment: return item.floor.map { "#\($0)楼" } ?? "评论"
            }
        }()
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.11), in: Capsule())
            .fixedSize()
    }

    @ViewBuilder
    private func actionBadge(_ action: RulingActionItem) -> some View {
        let color: Color = {
            switch action.tone {
            case .danger:   return .red
            case .warning:  return .orange
            case .info:     return .blue
            case .positive: return .green
            }
        }()
        Text(action.text)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize()
    }

    // MARK: - 分页加载
    private func load(reset: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let targetPage = reset ? 1 : page + 1
        guard targetPage <= 100 else {
            ended = true
            return
        }
        do {
            let res = try await PostRepository().rulingRecords(page: targetPage)
            error = nil
            total = res.total
            if reset {
                records = res.records
                page = 1
                ended = res.records.isEmpty || (res.total > 0 && res.records.count >= res.total)
            } else {
                let existing = Set(records.map(\.id))
                let appended = res.records.filter { !existing.contains($0.id) }
                records.append(contentsOf: appended)
                page = targetPage
                ended = appended.isEmpty || targetPage >= 100 || (res.total > 0 && records.count >= res.total)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    @ViewBuilder
    private var rulingSearchStatus: some View {
        HStack(spacing: 8) {
            if autoSearching {
                ProgressView().controlSize(.small)
                Text("正在检索「\(initialQuery)」的管理记录（第 \(page) 页）…")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                Text("前 \(page) 页暂未找到「\(initialQuery)」的记录")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                if !ended && page < 100 {
                    Button("继续查找") {
                        Task { await searchNextPages(limit: 8) }
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundColor(settings.accent)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }

    /// 自动向后翻页检索 initialQuery，命中/到底/达上限即停。
    private func searchNextPages(limit: Int) async {
        guard !autoSearching else { return }
        autoSearching = true
        defer { autoSearching = false }
        var scanned = 0
        while scanned < limit && !ended && page < 100
            && filteredRecords.isEmpty {
            if Task.isCancelled { break }
            await load(reset: false)
            scanned += 1
            if error != nil { break }
        }
    }

    private func loadMore() async {
        guard !ended, !loading else { return }
        await load(reset: false)
    }
}

/// 轻量流式换行布局（iOS 16+ 原生 Layout，用于管理动作胶囊自动换行）
private struct RulingFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - 收藏
struct FavoritesView: View {
    @EnvironmentObject var local: LocalStore
    @State private var posts: [PostSummary] = []
    @State private var page = 1
    @State private var hasMore = true
    @State private var pageSize = 0
    @State private var loading = false
    @State private var error: String?
    @State private var target: PostListTarget?
    @State private var backfillTask: Task<Void, Never>?
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if loading && posts.isEmpty { ProgressView().padding(30) }
                if let error, posts.isEmpty {
                    HStack(spacing: 10) {
                        Text(error).font(.footnote).foregroundColor(.secondary)
                        Button("重试") { Task { await loadMore() } }
                            .font(.footnote.weight(.semibold))
                    }
                    .padding(16)
                }
                ForEach(Array(posts.enumerated()), id: \.element.listID) { index, post in
                    // 收藏接口无作者数据：本地缓存/历史命中或后台
                    // 回填后显示头像、用户名与时间；未回填前不显示
                    // 占位头像假数据，只留标题与等级徽标。
                    VStack(spacing: 0) {
                        PostRow(post: post,
                                showAuthor: !post.author.isEmpty,
                                onOpen: { target = .post(post); local.recordView(post) })
                        Divider().padding(.leading, 16)
                    }
                    .onAppear {
                        // 滑到倒数第 3 条时提前无感预加载下一页；
                        // 分页出错时暂停自动触发，只留底部重试。
                        if hasMore, !loading, error == nil,
                           index >= max(0, posts.count - 3) {
                            Task { await loadMore() }
                        }
                    }
                }
                if posts.isEmpty && !loading && error == nil {
                    Text("暂无收藏").foregroundColor(.secondary).padding(30)
                }
                listFooter
            }
        }
        .navigationTitle("收藏").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .postListDestination($target)
        .task { await loadMore() }
        .onDisappear { backfillTask?.cancel() }
        .refreshable {
            backfillTask?.cancel()
            page = 1; posts = []; hasMore = true; pageSize = 0; error = nil
            await loadMore()
        }
        .scrollBounceBehavior(.always)
    }
    /// 列表底部：自动加载哨兵 / 加载中 / 分页错误重试 / 末页提示。
    @ViewBuilder
    private var listFooter: some View {
        if !posts.isEmpty {
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载更多…").font(.footnote).foregroundColor(.secondary)
                }
                .padding(.vertical, 16)
            } else if let error {
                HStack(spacing: 10) {
                    Text(error).font(.footnote).foregroundColor(.secondary)
                    Button("重试") { Task { await loadMore() } }
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
            } else if hasMore {
                // 底部兜底哨兵：首屏不足一屏或快速甩滑到底时自动补拉
                Color.clear
                    .frame(height: 24)
                    .onAppear { Task { await loadMore() } }
            } else {
                Text("没有更多了")
                    .font(.footnote)
                    .foregroundColor(Color.secondary.opacity(0.7))
                    .padding(.vertical, 16)
            }
        }
    }
    private func loadMore() async {
        guard !loading, hasMore else { return }
        loading = true; defer { loading = false }
        do {
            let rawMore = try await PostRepository().userPosts(uid: 0, tab: "favorites", page: page)
            // 1) 本地缓存/浏览历史即时回填头像、用户名与时间（0 延迟）
            let hydrated = rawMore.map { item -> PostSummary in
                var p = item
                if let m = local.cachedMeta(for: p.id) {
                    p.author = m.author
                    p.authorUID = m.authorUID
                    p.avatarURL = m.avatarURL
                    p.timeText = m.timeText
                    if p.category.isEmpty { p.category = m.category }
                }
                return p
            }
            let seen = Set(posts.map { $0.listID })
            let appended = hydrated.filter { !seen.contains($0.listID) }
            posts += appended
            // 接口无总数：以见过的最大整页条数为页大小，返回不足
            // 一整页（或为空）即末页，底部显示「没有更多了」。
            pageSize = max(pageSize, rawMore.count)
            hasMore = !rawMore.isEmpty && rawMore.count >= pageSize
            if !rawMore.isEmpty { page += 1 }
            error = nil
            // 2) 未命中的收藏帖后台限并发拉详情补齐并持久化，
            // 同一帖只拉一次，之后重启直接命中缓存。
            let missingIDs = appended.filter { $0.author.isEmpty }.map(\.id)
            if !missingIDs.isEmpty {
                startBackfill(for: missingIDs)
            }
        } catch { self.error = "加载失败：\(error.localizedDescription)" }
    }
    private func startBackfill(for ids: [Int]) {
        backfillTask?.cancel()
        let repo = PostRepository()
        backfillTask = Task {
            // 每次最多并发 3 个请求，避免触发站点频控
            let batchSize = 3
            var index = 0
            while index < ids.count && !Task.isCancelled {
                let slice = Array(ids[index..<min(index + batchSize, ids.count)])
                index += batchSize
                await withTaskGroup(of: (Int, FavoritePostMeta?).self) { group in
                    for pid in slice {
                        group.addTask {
                            guard let d = try? await repo.detail(id: pid, page: 1),
                                  !d.author.isEmpty else {
                                return (pid, nil)
                            }
                            let meta = FavoritePostMeta(
                                author: d.author,
                                authorUID: d.authorUID,
                                avatarURL: d.avatarURL ?? d.authorUID.map { "/avatar/\($0).png" },
                                timeText: d.timeText,
                                category: Category.fromSlug(d.categorySlug)?.rawValue ?? ""
                            )
                            return (pid, meta)
                        }
                    }
                    for await (pid, meta) in group {
                        guard !Task.isCancelled, let meta else { continue }
                        await MainActor.run {
                            local.saveFavoriteMeta(postID: pid, meta: meta)
                            if let idx = posts.firstIndex(where: { $0.id == pid }) {
                                posts[idx].author = meta.author
                                posts[idx].authorUID = meta.authorUID
                                posts[idx].avatarURL = meta.avatarURL
                                posts[idx].timeText = meta.timeText
                                if posts[idx].category.isEmpty { posts[idx].category = meta.category }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 关注 / 粉丝
struct ConnectionsView: View {
    var kind: String // follow / fans
    @EnvironmentObject var settings: AppSettings
    @State private var users: [NSUser] = []
    @State private var loading = false
    @State private var error: String?
    @State private var toast: String?
    var body: some View {
        List {
            if loading { HStack { Spacer(); ProgressView(); Spacer() } }
            if let error { Text(error).font(.footnote).foregroundColor(.secondary) }
            ForEach(users) { u in
                HStack(spacing: 12) {
                    NavigationLink { UserProfileView(uid: u.uid, name: u.displayName) } label: {
                        HStack(spacing: 12) {
                            AvatarView(uid: u.uid, pageURL: u.avatarURL, size: 44, name: u.displayName)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(u.displayName).font(settings.font(15, weight: .semibold))
                                    LevelBadge(level: u.level ?? 0)
                                    RoleBadges(roles: u.roles ?? [])
                                }
                                if let bio = u.bio, !bio.isEmpty {
                                    Text(bio).font(.footnote).foregroundColor(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                    Spacer()
                    Button(u.following ? "已关注" : (kind == "fans" ? "回关" : "关注")) {
                        Task { await toggleFollow(u) }
                    }
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(u.following ? Color.secondary.opacity(0.14) : settings.accent)
                    .foregroundColor(u.following ? .secondary : .white)
                    .cornerRadius(16)
                    .buttonStyle(.plain)
                }
            }
            if users.isEmpty && !loading && error == nil {
                Text(kind == "fans" ? "暂无粉丝" : "还没有关注任何人").foregroundColor(.secondary)
            }
        }
        .navigationTitle(kind == "fans" ? "粉丝" : "关注").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .alert("提示", isPresented: Binding(get: { toast != nil },
                                              set: { if !$0 { toast = nil } })) {
            Button("好") { toast = nil }
        }
            message: { Text(toast ?? "") }
        .task { await load() }
        .refreshable { await load() }
        .scrollBounceBehavior(.always)
    }
    private func load() async {
        loading = true; defer { loading = false }
        do { users = try await PostRepository().connections(kind: kind); error = nil }
        catch { self.error = "加载失败：\(error.localizedDescription)" }
    }
    private func toggleFollow(_ u: NSUser) async {
        do {
            try await ActionRepository().follow(uid: u.uid)
            if let i = users.firstIndex(where: { $0.uid == u.uid }) {
                users[i].following.toggle()
            }
        } catch { toast = "操作失败：\(error.localizedDescription)" }
    }
}

// MARK: - 邮箱（seek.li，API Key 绑定后原生收件箱）
struct MailboxView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var bound = SeekMailKey.isBound
    @State private var keyInput = ""
    @State private var binding = false
    @State private var mailboxes: [SeekMailbox] = []
    @State private var selectedMailbox: Int64?
    @State private var mails: [SeekMailItem] = []
    @State private var loading = false
    @State private var error: String?
    var body: some View {
        Group {
            if bound { inbox } else { bindForm }
        }
        .navigationTitle("邮箱").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .toolbar {
            if bound {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("解除绑定", role: .destructive) {
                            SeekMailKey.clear(); bound = false; mails = []; mailboxes = []
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
        .task { if bound { await loadAll() } }
    }
    private var bindForm: some View {
        Form {
            Section {
                Text("邮箱由 seek.li 提供。用 seek.li 控制台创建的 API Key 绑定后，可在 App 里收信、看验证码。Key 只保存在本机钥匙串。")
                    .font(.footnote).foregroundColor(.secondary)
                SecureField("粘贴 seek.li API Key", text: $keyInput)
                Button(binding ? "验证中…" : "绑定") { Task { await bind() } }
                    .disabled(binding || keyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if let error { Text(error).font(.footnote).foregroundColor(.red) }
            }
            Section {
                NavigationLink {
                    SiteWebPageView(title: "seek.li 控制台",
                                    url: URL(string: "https://seek.li/manage/developer")!)
                } label: { Text("去 seek.li 创建 Key") }
            } footer: {
                Text("创建 Key 时至少勾选 mailbox:read 与 mail:read 权限。")
            }
        }
    }
    private var inbox: some View {
        VStack(spacing: 0) {
            if !mailboxes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        mailboxChip(nil, "全部")
                        ForEach(mailboxes) { box in mailboxChip(box.id, box.address) }
                    }.padding(.horizontal, 16).padding(.vertical, 10)
                }
                Divider()
            }
            List {
                if loading { HStack { Spacer(); ProgressView(); Spacer() } }
                if let error { Text(error).font(.footnote).foregroundColor(.secondary) }
                ForEach(mails) { mail in
                    NavigationLink { MailDetailView(mail: mail) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                if !mail.isRead { Circle().fill(Color.orange).frame(width: 7, height: 7) }
                                Text(mail.fromName ?? mail.fromAddress)
                                    .font(settings.font(15, weight: mail.isRead ? .regular : .semibold))
                                    .lineLimit(1)
                                Spacer()
                                Text(mail.receivedAtText).font(.footnote).foregroundColor(.secondary)
                            }
                            Text(mail.subject).font(settings.font(14)).lineLimit(1)
                            if let code = mail.verificationCode {
                                Text("验证码 \(code)").font(.footnote).foregroundColor(.orange)
                            } else if !mail.bodyText.isEmpty {
                                Text(mail.bodyText).font(.footnote)
                                    .foregroundColor(.secondary).lineLimit(1)
                            }
                        }.padding(.vertical, 2)
                    }
                }
                if mails.isEmpty && !loading && error == nil {
                    Text("暂无邮件").foregroundColor(.secondary)
                }
            }
            .listStyle(.plain)
            .refreshable { await loadMails() }
            .scrollBounceBehavior(.always)
        }
    }
    private func mailboxChip(_ id: Int64?, _ label: String) -> some View {
        Button {
            selectedMailbox = id
            Task { await loadMails() }
        } label: {
            Text(label).font(.footnote)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(selectedMailbox == id ? settings.accent : Color.secondary.opacity(0.12))
                .foregroundColor(selectedMailbox == id ? .white : .primary)
                .cornerRadius(16)
        }.buttonStyle(.plain)
    }
    private func bind() async {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        binding = true; error = nil; defer { binding = false }
        do {
            // 先验证 Key 能读邮箱列表，成功才保存
            let boxes = try await SeekMailRepository().mailboxes(key: key)
            SeekMailKey.save(key)
            mailboxes = boxes; bound = true; keyInput = ""
            await loadMails()
        } catch { self.error = "绑定失败：\(error.localizedDescription)" }
    }
    private func loadAll() async {
        guard let key = SeekMailKey.load() else { bound = false; return }
        mailboxes = (try? await SeekMailRepository().mailboxes(key: key)) ?? []
        await loadMails()
    }
    private func loadMails() async {
        guard let key = SeekMailKey.load() else { return }
        loading = true; defer { loading = false }
        do {
            mails = try await SeekMailRepository().mails(key: key, mailboxID: selectedMailbox)
            error = nil
        } catch { self.error = "加载失败：\(error.localizedDescription)" }
    }
}

struct MailDetailView: View {
    var mail: SeekMailItem
    @EnvironmentObject var settings: AppSettings
    @State private var detail: SeekMailItem?
    @State private var error: String?
    private var shown: SeekMailItem { detail ?? mail }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(shown.subject).font(settings.font(18, weight: .bold))
                VStack(alignment: .leading, spacing: 3) {
                    Text("发件人：\(shown.fromName.map { "\($0) <\(shown.fromAddress)>" } ?? shown.fromAddress)")
                    if let to = shown.toAddress { Text("收件人：\(to)") }
                    if !shown.receivedAtText.isEmpty { Text(shown.receivedAtText) }
                }.font(.footnote).foregroundColor(.secondary)
                if let code = shown.verificationCode {
                    HStack {
                        Text("验证码").font(.footnote).foregroundColor(.secondary)
                        Text(code).font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundColor(.orange).textSelection(.enabled)
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.1)).cornerRadius(10)
                }
                Divider()
                if let error { Text(error).font(.footnote).foregroundColor(.secondary) }
                Text(shown.bodyText.isEmpty ? "（无正文）" : shown.bodyText)
                    .font(settings.font(15)).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .navigationTitle("邮件").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .task {
            guard let key = SeekMailKey.load() else { return }
            do { detail = try await SeekMailRepository().mail(key: key, id: mail.id) }
            catch { self.error = "正文加载失败，以下为摘要：\(error.localizedDescription)" }
        }
    }
}

// MARK: - 图床（NodeImage 授权管理）
struct NodeImageManageView: View {
    @State private var authorized = NodeImageKey.isAuthorized
    @State private var showAuth = false
    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 15)).foregroundColor(.purple)
                        .frame(width: 32, height: 32)
                        .background(Color.purple.opacity(0.13)).cornerRadius(8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("NodeImage 图床")
                        Text(authorized ? "已授权，发帖/回复可直接传图" : "未授权，传图前需用 NodeSeek 账号授权")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    Spacer()
                    if authorized {
                        Button("取消授权", role: .destructive) {
                            NodeImageKey.clear(); authorized = false
                        }.font(.footnote)
                    } else {
                        Button("授权") { showAuth = true }.font(.footnote)
                    }
                }
            }
            Section {
                NavigationLink {
                    SiteWebPageView(title: "NodeImage",
                                    url: URL(string: "https://www.nodeimage.com")!)
                } label: { Text("打开 NodeImage 管理我的图片") }
            }
        }
        .navigationTitle("图床").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .onAppear { authorized = NodeImageKey.isAuthorized }
        .sheet(isPresented: $showAuth) { NodeImageAuthSheet { authorized = true } }
    }
}

struct AccountsView: View {
    @Binding var showLogin: Bool
    @EnvironmentObject var session: SessionStore
    @Environment(\.dismiss) var dismiss
    var body: some View {
        List {
            ForEach(session.accounts) { a in
                HStack(spacing: 12) {
                    AvatarView(uid: a.uid, pageURL: nil, size: 40, name: accountDisplayName(a))
                    Text(accountDisplayName(a))
                    Spacer()
                    if a.id == session.currentID {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.orange)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    let targetID = a.id
                    session.switchAccount(targetID)
                    Task {
                        if let u = try? await PostRepository().currentUser(),
                           session.currentID == targetID {
                            session.setCurrentUser(u)
                        }
                    }
                    dismiss()
                }
                .swipeActions {
                    Button("删除", role: .destructive) { session.removeAccount(a.id) }
                }
            }
            Button {
                // 新账号走 LoginWebView 的 nonPersistent() 隔离存储，
                // 不清共享 WebView Cookie（会误伤当前账号的过盾/会话）。
                showLogin = true; dismiss()
            } label: { Label("添加账号", systemImage: "plus.circle") }
        }
        .navigationTitle("账号管理").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
    }
    /// 账号显示名一律用户名：当前账号优先用已刷新的 currentUser.name，
    /// 旧快照里若存了邮箱也不显示邮箱。
    private func accountDisplayName(_ a: AccountSnapshot) -> String {
        if a.id == session.currentID, let u = session.currentUser { return u.displayName }
        return sanitizedDisplayName(a.name, uid: a.uid)
    }
}

struct StickerManageView: View {
    @EnvironmentObject var local: LocalStore
    @State private var newSticker = ""
    @State private var showNodeImageAuth = false
    @State private var nodeImageAuthorized = NodeImageKey.isAuthorized
    var body: some View {
        List {
            Section("添加（输入 emoji 或文字表情）") {
                HStack {
                    TextField("例如 🐔", text: $newSticker)
                    Button("添加") {
                        let t = newSticker.trimmingCharacters(in: .whitespaces)
                        if !t.isEmpty && !local.stickers.contains(t) {
                            local.stickers.append(t); local.saveStickers()
                        }
                        newSticker = ""
                    }
                }
            }
            Section("我的表情包（回复框内可直接插入）") {
                ForEach(local.stickers, id: \.self) { s in Text(s).font(.title3) }
                    .onDelete { idx in local.stickers.remove(atOffsets: idx); local.saveStickers() }
                    .onMove { from, to in local.stickers.move(fromOffsets: from, toOffset: to); local.saveStickers() }
            }
        }
        .navigationTitle("表情包").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .toolbar { EditButton() }
    }
}

struct NotifySettingsView: View {
    @EnvironmentObject var settings: AppSettings
    var body: some View {
        Form {
            Section {
                Toggle("收件箱提醒", isOn: $settings.notifyInbox)
                Toggle("关键词提醒", isOn: $settings.notifyKeyword)
                Toggle("抽奖与开奖提醒", isOn: $settings.notifyLottery)
                if settings.notifyKeyword {
                    TextField("关键词，逗号分隔", text: $settings.keywordsText)
                }
            } footer: {
                Text("通过后台刷新检查新帖/未读并推送本地通知（系统调度，约 30 分钟起）；夜间免打扰时段不推送。")
            }
            Section {
                Button("请求通知权限") { NotifyService.requestAuth() }
                Button("立即检查一次") { Task { await NotifyService.check() } }
            }
        }
        .navigationTitle("通知提醒").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .onChange(of: settings.notifyInbox) { _, v in if v { NotifyService.requestAuth(); NotifyService.scheduleBackground() } }
        .onChange(of: settings.notifyKeyword) { _, v in if v { NotifyService.requestAuth(); NotifyService.scheduleBackground() } }
        .onChange(of: settings.notifyLottery) { _, v in if v { NotifyService.requestAuth(); NotifyService.scheduleBackground() } }
    }
}

// MARK: - 鸡腿流水
struct CreditListView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var records: [CreditRecord] = []
    @State private var page = 0
    @State private var total = 0
    @State private var loading = false
    @State private var error: String?
    private var hasMore: Bool { page < min(100, (total + 19) / 20) }
    var body: some View {
        List {
            if loading && records.isEmpty { HStack { Spacer(); ProgressView(); Spacer() } }
            if let error { Text(error).font(.footnote).foregroundColor(.secondary) }
            ForEach(records) { r in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.reason.isEmpty ? "鸡腿变动" : r.reason).font(settings.font(15))
                        Text(r.timeText).font(.footnote).foregroundColor(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(r.diff > 0 ? "+\(r.diff)" : "\(r.diff)")
                            .font(settings.font(16, weight: .semibold))
                            .foregroundColor(r.diff >= 0 ? .orange : .secondary)
                        Text(verbatim: "余额 \(r.balance)").font(.footnote).foregroundColor(.secondary)
                    }
                }.padding(.vertical, 2)
            }
            if records.isEmpty && !loading && error == nil {
                Text("暂无鸡腿流水").foregroundColor(.secondary)
            }
            if hasMore && !records.isEmpty {
                Button(loading ? "加载中…" : "加载更多") { Task { await loadMore() } }
                    .disabled(loading)
            }
        }
        .navigationTitle("鸡腿流水").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .task { if records.isEmpty { await loadMore() } }
        .refreshable { page = 0; records = []; await loadMore() }
        .scrollBounceBehavior(.always)
    }
    private func loadMore() async {
        guard !loading else { return }
        loading = true; defer { loading = false }
        do {
            let result = try await ActionRepository().creditRecords(page: page + 1)
            records += result.records; total = result.total; page += 1; error = nil
        } catch { self.error = "加载失败：\(error.localizedDescription)" }
    }
}

// MARK: - 星辰记录
struct StardustListView: View {
    var uid: Int
    @EnvironmentObject var settings: AppSettings
    @State private var records: [StardustRecord] = []
    @State private var cursor: Int?
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    var body: some View {
        List {
            if loading && records.isEmpty { HStack { Spacer(); ProgressView(); Spacer() } }
            if let error { Text(error).font(.footnote).foregroundColor(.secondary) }
            ForEach(records) { r in
                HStack(spacing: 12) {
                    if let peer = r.peerUID, peer > 0 {
                        AvatarView(uid: peer, pageURL: nil, size: 36, name: "")
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.reason.isEmpty ? "星辰变动" : r.reason).font(settings.font(15))
                        Text(r.timeText).font(.footnote).foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(r.diff > 0 ? "+\(r.diff)" : "\(r.diff)")
                        .font(settings.font(16, weight: .semibold))
                        .foregroundColor(r.diff >= 0 ? .orange : .secondary)
                }.padding(.vertical, 2)
            }
            if records.isEmpty && !loading && error == nil {
                Text("暂无星辰记录").foregroundColor(.secondary)
            }
            if hasMore && !records.isEmpty {
                Button(loading ? "加载中…" : "加载更多") { Task { await loadMore() } }
                    .disabled(loading)
            }
        }
        .navigationTitle("星辰记录").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .task { if records.isEmpty { await loadMore() } }
        .refreshable { cursor = nil; records = []; hasMore = true; await loadMore() }
        .scrollBounceBehavior(.always)
    }
    private func loadMore() async {
        guard !loading, hasMore else { return }
        loading = true; defer { loading = false }
        do {
            let result = try await ActionRepository().stardustRecords(uid: uid, beforeID: cursor)
            let seen = Set(records.map { $0.id })
            records += result.records.filter { !seen.contains($0.id) }
            cursor = result.cursor; hasMore = result.hasMore && !result.records.isEmpty
            error = nil
        } catch { self.error = "加载失败：\(error.localizedDescription)" }
    }
}

// MARK: - 我的主题帖 / 我的评论
struct MyContentListView: View {
    var uid: Int
    var tab: String // posts / comments
    var title: String
    @EnvironmentObject var local: LocalStore
    @State private var posts: [PostSummary] = []
    @State private var page = 1
    @State private var hasMore = true
    @State private var pageSize = 0
    @State private var loading = false
    @State private var error: String?
    @State private var target: PostListTarget?
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if loading && posts.isEmpty { ProgressView().padding(30) }
                if let error, posts.isEmpty {
                    HStack(spacing: 10) {
                        Text(error).font(.footnote).foregroundColor(.secondary)
                        Button("重试") { Task { await loadMore() } }
                            .font(.footnote.weight(.semibold))
                    }
                    .padding(16)
                }
                ForEach(Array(posts.enumerated()), id: \.element.listID) { index, post in
                    VStack(spacing: 0) {
                        PostRow(post: post,
                                onOpen: { target = .post(post); local.recordView(post) })
                        Divider().padding(.leading, 16)
                    }
                    .onAppear {
                        // 滑到倒数第 3 条时提前无感预加载下一页；
                        // 分页出错时暂停自动触发，只留底部重试。
                        if hasMore, !loading, error == nil,
                           index >= max(0, posts.count - 3) {
                            Task { await loadMore() }
                        }
                    }
                }
                if posts.isEmpty && !loading && error == nil {
                    Text(tab == "comments" ? "暂无评论" : "暂无主题帖")
                        .foregroundColor(.secondary).padding(30)
                }
                listFooter
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .postListDestination($target)
        .task { if posts.isEmpty { await loadMore() } }
        .refreshable { page = 1; posts = []; hasMore = true; pageSize = 0; error = nil; await loadMore() }
        .scrollBounceBehavior(.always)
    }
    /// 列表底部：自动加载哨兵 / 加载中 / 分页错误重试 / 末页提示。
    @ViewBuilder
    private var listFooter: some View {
        if !posts.isEmpty {
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载更多…").font(.footnote).foregroundColor(.secondary)
                }
                .padding(.vertical, 16)
            } else if let error {
                HStack(spacing: 10) {
                    Text(error).font(.footnote).foregroundColor(.secondary)
                    Button("重试") { Task { await loadMore() } }
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
            } else if hasMore {
                // 底部兜底哨兵：首屏不足一屏或快速甩滑到底时自动补拉
                Color.clear
                    .frame(height: 24)
                    .onAppear { Task { await loadMore() } }
            } else {
                Text("没有更多了")
                    .font(.footnote)
                    .foregroundColor(Color.secondary.opacity(0.7))
                    .padding(.vertical, 16)
            }
        }
    }
    private func loadMore() async {
        guard !loading, hasMore else { return }
        loading = true; defer { loading = false }
        do {
            if tab == "comments" {
                // 评论按接口原始条数 rawCount 判断分页：过滤 #0 主楼后
                // 整页有效评论为空时自动顺延，最多 3 页，避免提前断页。
                var seen = Set(posts.map { $0.listID })
                var addedAny = false
                for _ in 0..<3 {
                    let res = try await PostRepository().userCommentsPage(uid: uid, page: page)
                    let fresh = res.items.filter { seen.insert($0.listID).inserted }
                    if !fresh.isEmpty {
                        posts += fresh
                        addedAny = true
                    }
                    pageSize = max(pageSize, res.rawCount)
                    hasMore = res.rawCount > 0 && res.rawCount >= pageSize
                    if res.rawCount > 0 { page += 1 }
                    if addedAny || !hasMore { break }
                }
            } else {
                let more = try await PostRepository().userPosts(uid: uid, tab: tab, page: page)
                let seen = Set(posts.map { $0.listID })
                posts += more.filter { !seen.contains($0.listID) }
                // 接口无总数：以见过的最大整页条数为页大小，返回不足
                // 一整页（或为空）即末页，底部显示「没有更多了」。
                pageSize = max(pageSize, more.count)
                hasMore = !more.isEmpty && more.count >= pageSize
                if !more.isEmpty { page += 1 }
            }
            error = nil
        } catch { self.error = "加载失败：\(error.localizedDescription)" }
    }
}

// MARK: - 编辑资料（图4：大头像居中，Bio / 签名 / Readme，保存真提交）
struct EditProfileView: View {
    var user: NSUser
    var onSaved: () -> Void
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @State private var bio: String
    @State private var signature: String
    @State private var readme: String
    @State private var loaded = false
    @State private var loadFailed = false
    init(user: NSUser, onSaved: @escaping () -> Void) {
        self.user = user; self.onSaved = onSaved
        // 先用已知的当前值预填，拉取失败也不会显示空、更不会保存时清掉
        _bio = State(initialValue: user.bio ?? "")
        _signature = State(initialValue: user.signature ?? "")
        _readme = State(initialValue: user.readme ?? "")
    }
    @State private var saving = false
    @State private var toast: String?
    @State private var savedOK = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showPhotoPicker = false
    @State private var pickedImage: UIImage?
    @State private var uploadingAvatar = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Button { showPhotoPicker = true } label: {
                    ZStack(alignment: .bottomTrailing) {
                        if let pickedImage {
                            Image(uiImage: pickedImage).resizable().scaledToFill()
                                .frame(width: 110, height: 110).clipShape(Circle())
                        } else {
                            AvatarView(uid: user.uid, pageURL: user.avatarURL,
                                       size: 110, name: user.displayName)
                        }
                        Image(systemName: uploadingAvatar ? "arrow.triangle.2.circlepath" : "camera.fill")
                            .font(.system(size: 13)).foregroundColor(.white)
                            .frame(width: 30, height: 30)
                            .background(settings.accent).clipShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                Text("点头像更换").font(.footnote).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity).padding(.bottom, 8)

                field("Bio", placeholder: "一句话介绍自己", text: $bio, lines: 1...3)
                field("签名", placeholder: "楼层下方显示，支持 Markdown", text: $signature, lines: 2...5)
                field("Readme", placeholder: "主页里的自我介绍，支持 Markdown", text: $readme, lines: 4...10)
                if !loaded { ProgressView().frame(maxWidth: .infinity).padding(16) }
                if loadFailed {
                    Text("资料拉取失败，已显示本地缓存；为避免清空已有签名，暂时不能保存，退出重进再试")
                        .font(.footnote).foregroundColor(.red).padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 16)
        }
        .navigationTitle("编辑资料").navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(saving ? "保存中…" : "保存") { Task { await save() } }
                    .disabled(saving || !loaded || loadFailed)
            }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    await uploadAvatar(img)
                }
                photoItem = nil
            }
        }
        .alert("提示", isPresented: Binding(get: { toast != nil },
                                              set: { if !$0 { toast = nil } })) {
            Button("好") {
                toast = nil
                // 保存成功在确认回调里 dismiss，不与弹窗退场冲突。
                if savedOK { savedOK = false; dismiss() }
            }
        } message: { Text(toast ?? "") }
        .task { await load() }
    }
    private func field(_ label: String, placeholder: String,
                       text: Binding<String>, lines: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.footnote).foregroundColor(.secondary)
            TextField(placeholder, text: text, axis: .vertical)
                .lineLimit(lines).font(settings.font(16))
            Divider().padding(.top, 8)
        }
        .padding(.vertical, 12)
    }
    private func load() async {
        // 回填当前值：getInfo?readme=1&signature=1 的 bio/signature_markdown/readme
        // （签名键名是 signature_markdown，旧代码读 signatureMarkdown 导致回填为空）。
        // 拉取成功即采信服务端值，包括已被网页清空的空字段
        // （空覆盖本地旧值）；拉取整体失败才保留本地预填并
        // 禁止保存，绝不因失败把已有签名/Bio/Readme 清空。
        if let full = try? await PostRepository().user(uid: user.uid, includeSignature: true) {
            // 服务端明确返回空串才覆盖清空；字段缺失（nil）保留本地预填，
            // 避免兜底路径没带 signature 时误清签名（P1-6）。
            if let v = full.bio { bio = v }
            if let v = full.signature { signature = v }
            if let v = full.readme { readme = v }
            loaded = true
        } else {
            loadFailed = true
            loaded = true
        }
    }
    private func save() async {
        savedOK = false
        saving = true; defer { saving = false }
        do {
            try await ActionRepository().updateIntroduction(
                bio: bio, signature: signature, readme: readme)
            if var u = session.currentUser {
                u.bio = bio.isEmpty ? nil : bio
                u.signature = signature.isEmpty ? nil : signature
                u.readme = readme.isEmpty ? nil : readme
                session.setCurrentUser(u)
            }
            savedOK = true
            toast = "保存成功"
            onSaved()
        } catch {
            savedOK = false
            toast = "保存失败：\(error.localizedDescription)"
        }
    }
    private func uploadAvatar(_ img: UIImage) async {
        savedOK = false
        uploadingAvatar = true; defer { uploadingAvatar = false }
        // 居中裁成方形再缩到 256，PNG 上传（网页组件裁 100×100，这里给足清晰度）
        guard let png = Self.squarePNG(img, side: 256) else {
            toast = "图片处理失败，换一张试试"; return
        }
        do {
            try await ActionRepository().uploadAvatar(pngData: png)
            pickedImage = img
            await ImageLoader.shared.invalidateAvatar(uid: user.uid)
            toast = "头像已更新"
            onSaved()
        } catch { toast = "头像上传失败：\(error.localizedDescription)" }
    }
    private static func squarePNG(_ img: UIImage, side: CGFloat) -> Data? {
        let size = img.size
        let crop = min(size.width, size.height)
        let rect = CGRect(x: (size.width - crop) / 2, y: (size.height - crop) / 2,
                          width: crop, height: crop)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let out = renderer.image { _ in
            img.draw(in: CGRect(x: -rect.origin.x * side / crop,
                                y: -rect.origin.y * side / crop,
                                width: size.width * side / crop,
                                height: size.height * side / crop))
        }
        return out.pngData()
    }
}

// MARK: - 顶栏与底栏外观 & 缩回/固定设置
/// 设置页顶部悬浮吸顶实时预览容器（1.7）：预览卡固定在导航栏
/// 正下方，滑到最底部调参数也能实时看到；可收起/展开腾空间。
struct StickyPreviewContainer<Content: View>: View {
    var title: String
    @Binding var expanded: Bool
    @EnvironmentObject var settings: AppSettings
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        expanded.toggle()
                    }
                } label: {
                    Label(expanded ? "收起" : "展开",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium))
                        .foregroundColor(settings.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            if expanded {
                content()
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct ChromeBarSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @State private var previewExpanded = true

    /// 绑定系统 ColorPicker（读取/写回 chromeTintHex）
    private var customColorBinding: Binding<Color> {
        Binding(
            get: {
                let ui = settings.resolvedChromeTintBaseColor(dark: scheme == .dark)
                return Color(uiColor: ui)
            },
            set: { newColor in
                let ui = UIColor(newColor)
                settings.chromeTintHex = ui.chromeHexString
            }
        )
    }

    var body: some View {
        List {
            // 2. 顶部 / 底部栏缩回与固定
            Section {
                Toggle(isOn: $settings.topBarAutoHide) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("顶栏滚动自动缩回")
                        Text(settings.topBarAutoHide ? "上滑隐藏、下滑出现" : "始终固定在屏幕顶部")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .onChange(of: settings.topBarAutoHide) { _, _ in
                    ScrollChromeController.shared.applyPinSettings()
                }

                Toggle(isOn: $settings.bottomBarAutoHide) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("底栏滚动自动缩回")
                        Text(settings.bottomBarAutoHide ? "上滑缩成小胶囊，点击展开" : "始终固定展开在底部")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .onChange(of: settings.bottomBarAutoHide) { _, _ in
                    ScrollChromeController.shared.applyPinSettings()
                }
            } header: {
                Text("滚动缩回与固定")
            }

            // 3. 顶栏与底栏材质样式（分开设置，1.5 拆分 / 1.7 八款卡片网格）
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("顶栏样式")
                        .font(.subheadline.weight(.medium))
                    styleGrid(selection: Binding(
                        get: { settings.topChromeGlassStyle },
                        set: { settings.topChromeGlassStyle = $0 }))
                }
                .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 8) {
                    Text("底栏样式")
                        .font(.subheadline.weight(.medium))
                    styleGrid(selection: Binding(
                        get: { settings.bottomChromeGlassStyle },
                        set: { settings.bottomChromeGlassStyle = $0 }))
                }
                .padding(.vertical, 4)
            } header: {
                Text("材质样式（顶栏 / 底栏分开设置）")
            }

            // 4. 颜色调节（预设色板 + 自定义取色）
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(AppSettings.chromeColorPresets) { preset in
                            let selected = settings.chromeTintHex.caseInsensitiveCompare(preset.hex) == .orderedSame
                            Button {
                                settings.chromeTintHex = preset.hex
                            } label: {
                                VStack(spacing: 6) {
                                    Circle()
                                        .fill(preset.previewColor)
                                        .frame(width: 30, height: 30)
                                        .overlay(
                                            Circle().stroke(
                                                selected ? settings.accent : Color.secondary.opacity(0.3),
                                                lineWidth: selected ? 2.5 : 1)
                                        )
                                        .overlay {
                                            if selected {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 11, weight: .bold))
                                                    .foregroundColor(preset.id == "slate" ? .white : settings.accent)
                                            }
                                        }
                                    Text(preset.name)
                                        .font(.caption2)
                                        .foregroundColor(selected ? settings.accent : .secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                ColorPicker("自定义颜色", selection: customColorBinding, supportsOpacity: false)
            } header: {
                Text("底色调节")
            }

            // 5. 透明度与描边滑块
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("背景透明度")
                        Spacer()
                        Text("\(Int(round(settings.chromeTintAlpha * 100)))%")
                            .font(.footnote.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.chromeTintAlpha, in: 0.0...0.95, step: 0.01)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("边缘描边强度")
                        Spacer()
                        Text("\(Int(round(settings.chromeBorderAlpha * 100)))%")
                            .font(.footnote.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.chromeBorderAlpha, in: 0.0...0.28, step: 0.01)
                }
            } header: {
                Text("透明度与边框")
            }

            // 5.5 顶栏与底栏上下宽度（高度）独立调节
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("顶栏上下宽度（高度）")
                        Spacer()
                        Text(verbatim: "\(Int(round(settings.topBarH))) pt")
                            .font(.footnote.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.topBarHeight, in: 36...60, step: 1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("底栏上下宽度（高度）")
                        Spacer()
                        Text(verbatim: "\(Int(round(settings.bottomBarH))) pt")
                            .font(.footnote.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.bottomBarHeight, in: 52...80, step: 1)
                }
            } header: {
                Text("尺寸调节（上下分开设置）")
            }

            // 6. 恢复默认
            Section {
                Button(role: .destructive) {
                    withAnimation {
                        settings.resetChromeBarAppearance()
                        ScrollChromeController.shared.applyPinSettings()
                    }
                } label: {
                    HStack {
                        Spacer()
                        Text("恢复默认外观与滚动行为")
                        Spacer()
                    }
                }
            }
        }
        .themedListBackground()
        .safeAreaInset(edge: .top, spacing: 0) {
            StickyPreviewContainer(title: "实时预览",
                                   expanded: $previewExpanded) {
                previewCard
            }
        }
        .navigationTitle("顶栏与底栏外观")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
    }

    /// 2 列液态样式卡片网格（8 款完整显示标题与质感差异，1.7）
    private func styleGrid(selection: Binding<ChromeGlassStyle>) -> some View {
        let cols = [GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8)]
        return LazyVGrid(columns: cols, spacing: 8) {
            ForEach(ChromeGlassStyle.allCases) { style in
                styleCard(style, active: selection.wrappedValue == style) {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        selection.wrappedValue = style
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func styleCard(_ style: ChromeGlassStyle, active: Bool,
                           action: @escaping () -> Void) -> some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: style.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(active ? Color.white : settings.accent)
                    .frame(width: 26, height: 26)
                    .background(active ? settings.accent
                                    : settings.accent.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 7,
                                                     style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(style.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(style.subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(
                active ? settings.accent.opacity(0.12)
                       : theme.surfaceBackground,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(active ? settings.accent
                                   : Color.secondary.opacity(0.18),
                            lineWidth: active ? 1.4 : 0.6)
            )
        }
        .buttonStyle(.plain)
    }

    /// 模拟真实页面底图（含彩色内容块）叠加真实 ChromeGlassCapsule，所见即所得
    private var previewCard: some View {
        ZStack {
            // 模拟主页面内容背景（含色块，方便观察透光折射效果）
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(settings.accent.opacity(0.28))
                        .frame(width: 64, height: 34)
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.28))
                            .frame(height: 10)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.16))
                            .frame(width: 140, height: 8)
                    }
                }
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.blue.opacity(0.22))
                        .frame(height: 36)
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.purple.opacity(0.22))
                        .frame(height: 36)
                }
            }
            .padding(14)

            VStack(spacing: 16) {
                // 模拟顶栏胶囊（实时跟随 topBarH）
                HStack(spacing: 8) {
                    Text("全部").font(.caption).foregroundColor(.primary)
                    Text("推荐")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(settings.accent)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(settings.accent.opacity(0.24))
                        .clipShape(Capsule())
                    Text("技术").font(.caption).foregroundColor(.primary)
                    Text("情报").font(.caption).foregroundColor(.primary)
                    Text("测评").font(.caption).foregroundColor(.primary)
                }
                .padding(.horizontal, 12)
                .frame(height: settings.topBarH)
                .chromeGlassCapsule(radius: settings.topBarH / 2, fallbackIntensity: 100, slot: .top)

                // 模拟底栏胶囊（实时跟随 bottomBarH）
                HStack(spacing: 22) {
                    Image(systemName: "house.fill").foregroundColor(settings.accent)
                    Image(systemName: "clock.arrow.circlepath").foregroundColor(.primary)
                    Image(systemName: "magnifyingglass").foregroundColor(.primary)
                    Image(systemName: "bell").foregroundColor(.primary)
                    Image(systemName: "person").foregroundColor(.primary)
                }
                .font(.system(size: 16))
                .padding(.horizontal, 22)
                .frame(height: settings.bottomBarH)
                .chromeGlassCapsule(radius: settings.bottomBarH / 2, fallbackIntensity: 130, slot: .bottom)
            }
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity)
        .background(settings.resolvedPageBackground(dark: scheme == .dark))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
        )
    }
}


// MARK: - 布局大小设置（二级页）
// 滑块与示例从「我的」设置页移入二级页，设置页只留入口行
// （当前百分比）。调节实时生效、持久保存，旧值保留。
struct LayoutSizeSettingsView: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("当前缩放比例")
                        Spacer()
                        Text(verbatim: "\(Int((settings.layout * 100).rounded()))%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                        if abs(settings.layoutScale - 1.0) > 0.001 {
                            Button("默认") { settings.layoutScale = 1.0 }
                                .font(.footnote)
                        }
                    }
                    HStack(spacing: 10) {
                        Text("小").font(.footnote).foregroundColor(.secondary)
                        Slider(value: $settings.layoutScale, in: 0.8...1.25)
                            .tint(settings.accent)
                        Text("大").font(.footnote).foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("帖子列表布局缩放")
            }

            Section {
                VStack(spacing: 0) {
                    sampleRow(title: "iOS 客户端布局大小实时预览示例", meta: "云峰 · 4m ago · 技术")
                    Divider()
                    sampleRow(title: "【测评】美西三网优化线路晚高峰延迟与丢包测试", meta: "sryios · 1h ago · 测评")
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            } header: {
                Text("效果演示")
            }
        }
        .navigationTitle("布局大小")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
    }

    private func sampleRow(title: String, meta: String) -> some View {
        HStack(alignment: .top, spacing: 10 * settings.layout) {
            Circle().fill(settings.accent.opacity(0.22))
                .frame(width: 44 * settings.layout, height: 44 * settings.layout)
            VStack(alignment: .leading, spacing: 4 * settings.layout) {
                Text(title)
                    .font(settings.font(16.5 * settings.layoutFontScale, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                Text(meta)
                    .font(settings.font(13 * settings.layoutFontScale))
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10 * settings.layout)
    }
}

// MARK: - 字体大小设置（二级页）
// 连续滑杆 85%–135% + 快捷档位 + 实时预览，与布局大小同风格；
// 调节实时生效、持久保存，旧四档在 AppSettings.init 一次性迁移。
struct FontSizeSettingsView: View {
    @EnvironmentObject var settings: AppSettings

    private let quickPresets: [(String, Double)] = [
        ("偏小", 0.88),
        ("标准", 1.00),
        ("偏大", 1.12),
        ("特大", 1.25)
    ]

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("当前字号比例")
                        Spacer()
                        Text(verbatim: "\(Int((settings.clampedFontScale * 100).rounded()))%（\(String(format: "%.1f", settings.baseFontSize))pt）")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                        if abs(settings.fontScale - 1.0) > 0.005 {
                            Button("默认") { settings.fontScale = 1.0 }
                                .font(.footnote)
                        }
                    }

                    HStack(spacing: 10) {
                        Text("A").font(.system(size: 13)).foregroundColor(.secondary)
                        Slider(value: $settings.fontScale, in: 0.85...1.35, step: 0.01)
                            .tint(settings.accent)
                        Text("A").font(.system(size: 20, weight: .medium)).foregroundColor(.secondary)
                    }

                    HStack(spacing: 8) {
                        ForEach(quickPresets, id: \.0) { title, value in
                            let selected = abs(settings.fontScale - value) < 0.015
                            Button {
                                settings.fontScale = value
                            } label: {
                                Text(title)
                                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                    .foregroundColor(selected ? Color.white : Color.primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(
                                        selected ? settings.accent : Color.secondary.opacity(0.12),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("全局字体自由调节")
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("【测评】美西三网优化线路晚高峰延迟与丢包测试")
                        .font(settings.font(17, weight: .bold))
                        .foregroundColor(.primary)
                    Text("拖动上方滑杆可实时预览帖子标题、正文与评论楼层的阅读观感，支持 85% 到 135% 任意比例微调。")
                        .font(settings.font(15))
                        .foregroundColor(Color.primary.opacity(0.88))
                        .lineSpacing(4)
                    HStack(spacing: 6) {
                        Text("sryios").font(settings.font(13.5, weight: .semibold))
                        Text("· 2min ago · #1").font(settings.font(12.5)).foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 6)
            } header: {
                Text("效果预览")
            }
        }
        .navigationTitle("字体大小")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
    }
}


// MARK: - 板块排序与隐藏
/// 首页顶栏板块拖拽排序 + 开关隐藏（「全部」常驻不可隐藏）。
/// 只影响首页顶栏展示，发帖分类选择不受影响。
struct CategoryManageView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var items: [Category] = []

    var body: some View {
        List {
            Section {
                ForEach(items) { c in
                    HStack {
                        Text(c.rawValue)
                            .font(settings.font(15))
                        Spacer()
                        if c == .all {
                            Text("默认常驻")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            Toggle("", isOn: Binding(
                                get: { !settings.hiddenCategorySet.contains(c) },
                                set: { settings.setCategory(c, hidden: !$0) }
                            ))
                            .labelsHidden()
                            .tint(settings.accent)
                        }
                    }
                }
                .onMove { from, to in
                    items.move(fromOffsets: from, toOffset: to)
                    settings.saveCategoryOrder(items)
                }
            } header: {
                Text("按住右侧三条杠拖动排序，关闭开关即可隐藏板块")
            }

            Section {
                Button("恢复默认排序与显示", role: .destructive) {
                    settings.resetCategories()
                    items = settings.orderedCategories
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("板块排序与隐藏")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .onAppear { items = settings.orderedCategories }
    }
}

// MARK: - 首页悬浮按钮设置
struct HomeFloatingButtonsSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    var body: some View {
        Form {
            Section {
                Toggle("显示刷新按钮", isOn: $settings.showRefreshButton)
                Toggle("显示排序按钮", isOn: $settings.showSortButton)
                Toggle("显示发帖按钮", isOn: $settings.showNewPostButton)
            } header: {
                Text("首页右下角悬浮按钮")
            } footer: {
                Text("关闭后对应的悬浮按钮将在首页隐藏；下拉刷新仍可正常使用。")
            }
        }
        .tint(settings.accent)
        .navigationTitle("首页悬浮按钮")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
    }
}

/// 点「我的」等级徽标进入的「今日进度」页：等级进度 + 今日
/// 发帖/评论可得鸡腿 + 今日免费投喂。100% 当前账号服务端
/// 数据（getInfo + 鸡腿流水聚合，1.1.36 移除本地计数），
/// 切号自动重拉；拿不到显示加载/失败重试，不编造数值。
/// 不加 hidesBottomBar：按文档保留底部 Tab 栏可见。
struct LevelProgressView: View {
    let user: NSUser
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore

    @State private var coin: Int?
    @State private var level: Int?
    /// 官方 /api/progress/today 真实已用数与上限（1.1.37）；
    /// dailyLoaded 前不展示，避免假 0。
    @State private var progressData = DailyProgressData(
        postBonusCount: 0, maxPostBonusCount: 4,
        commentBonusCount: 0, maxCommentBonusCount: 20,
        freeLikeUsed: 0, maxFreeLike: 3)
    @State private var loading = false
    @State private var dailyLoaded = false
    @State private var dailyError: String?

    init(user: NSUser) {
        self.user = user
        _coin = State(initialValue: user.coin)
        _level = State(initialValue: user.level ?? levelFromCoin(user.coin))
    }

    private var levelFloor: Int { 100 * (level ?? 0) * (level ?? 0) }
    private var nextLevelTarget: Int {
        100 * ((level ?? 0) + 1) * ((level ?? 0) + 1)
    }
    private var levelProgress: Double {
        guard let level, let coin else { return 0 }
        if level >= 6 { return 1.0 }
        let span = max(1, nextLevelTarget - levelFloor)
        return min(1.0, max(0.0, Double(coin - levelFloor) / Double(span)))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text("今日进度")
                        .font(settings.font(14, weight: .regular))
                        .foregroundColor(.secondary)
                    Spacer()
                    if loading {
                        ProgressView().scaleEffect(0.75)
                    }
                }
                .padding(.top, 8)

                // 1. 等级进度（官网公式 100 × lv²）
                if let level, let coin {
                    progressBlock(
                        title: "等级进度",
                        progress: levelProgress,
                        left: "Lv\(level)",
                        center: level >= 6 ? "\(coin)" : "\(coin) / \(nextLevelTarget)",
                        right: level >= 6 ? "满级" : "Lv\(level + 1)"
                    )
                } else {
                    progressBlock(
                        title: "等级进度", progress: 0,
                        left: "Lv—", center: "加载中…", right: "Lv—")
                }

                if dailyLoaded {
                    // 2. 今日发帖可得鸡腿（上限用服务端返回值）
                    progressBlock(
                        title: "今日发帖可得鸡腿",
                        progress: Double(progressData.postBonusCount)
                            / Double(max(1, progressData.maxPostBonusCount)),
                        left: "已得 \(progressData.postBonusCount)",
                        center: "\(progressData.postBonusCount) / \(progressData.maxPostBonusCount)",
                        right: "上限 \(progressData.maxPostBonusCount)"
                    )
                    // 3. 今日评论可得鸡腿
                    progressBlock(
                        title: "今日评论可得鸡腿",
                        progress: Double(progressData.commentBonusCount)
                            / Double(max(1, progressData.maxCommentBonusCount)),
                        left: "已得 \(progressData.commentBonusCount)",
                        center: "\(progressData.commentBonusCount) / \(progressData.maxCommentBonusCount)",
                        right: "上限 \(progressData.maxCommentBonusCount)"
                    )
                    // 4. 今日免费投喂鸡腿
                    progressBlock(
                        title: "今日免费投喂鸡腿",
                        progress: Double(progressData.freeLikeUsed)
                            / Double(max(1, progressData.maxFreeLike)),
                        left: "已投 \(progressData.freeLikeUsed)",
                        center: "\(progressData.freeLikeUsed) / \(progressData.maxFreeLike)",
                        right: "共 \(progressData.maxFreeLike)"
                    )
                } else if let dailyError {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("今日进度加载失败：\(dailyError)")
                            .font(settings.font(14))
                            .foregroundColor(.secondary)
                        Button("重试") { Task { await reload() } }
                            .font(settings.font(14, weight: .semibold))
                            .foregroundColor(settings.accent)
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView().scaleEffect(0.85)
                        Text("正在统计今日鸡腿…")
                            .font(settings.font(14))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            // 底栏保留可见，内容底部留出栏高不被遮挡
            .padding(.bottom, 110 - AppSettings.bottomBarDownShift)
        }
        .appPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .glassBackButton()
        .task(id: "\(user.uid)#\(session.currentID)") { await reload() }
        .refreshable { await reload() }
    }

    private func progressBlock(
        title: String,
        progress: Double,
        left: String,
        center: String,
        right: String
    ) -> some View {
        let clamped = min(1.0, max(0.0, progress))
        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(settings.font(15, weight: .semibold))
                .foregroundColor(.primary)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.12))
                        .frame(height: 5)
                    Capsule()
                        .fill(Color.orange)
                        .frame(width: max(clamped > 0 ? 6 : 0,
                                          geo.size.width * clamped),
                               height: 5)
                        .animation(.easeOut(duration: 0.3), value: clamped)
                }
            }
            .frame(height: 5)

            ZStack {
                HStack {
                    Text(left)
                    Spacer()
                    Text(right)
                }
                Text(center)
                    .monospacedDigit()
            }
            .font(settings.font(13))
            .foregroundColor(.secondary)
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        // 同步最新鸡腿余额与等级（getInfo 真实数据）
        if let profile = try? await PostRepository().user(uid: user.uid) {
            if let c = profile.coin {
                coin = c
                level = profile.level ?? levelFromCoin(c) ?? level
            } else if let lv = profile.level {
                level = lv
            }
        }
        // 官方 /api/progress/today 实时进度（1.1.37，不再翻流水）
        do {
            progressData = try await ActionRepository().todayProgress()
            dailyLoaded = true
            dailyError = nil
        } catch {
            if !dailyLoaded {
                dailyError = error.localizedDescription
            }
        }
    }
}


// MARK: - 页面背景底色自定义设置（1.5）
struct PageBackgroundSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @State private var previewExpanded = true

    private var customBgBinding: Binding<Color> {
        Binding(
            get: { settings.resolvedPageBackground(dark: scheme == .dark) },
            set: { newColor in
                settings.pageBackgroundHex = UIColor(newColor).chromeHexString
            }
        )
    }

    var body: some View {
        List {
            Section {
                presetGrid
                ColorPicker("自由选择背景底色", selection: customBgBinding, supportsOpacity: false)
            } header: {
                Text("背景底色选择")
            } footer: {
                Text("选择自定义底色后将覆盖首页、帖子详情、搜索、历史、消息与个人主页背景；点击下方按钮可恢复随系统日夜模式切换。")
            }

            Section {
                Button(role: .destructive) {
                    withAnimation { settings.resetPageBackground() }
                } label: {
                    HStack {
                        Spacer()
                        Text("恢复跟随系统背景色")
                        Spacer()
                    }
                }
                .disabled(settings.pageBackgroundHex.isEmpty)
            }
        }
        .themedListBackground()
        .safeAreaInset(edge: .top, spacing: 0) {
            StickyPreviewContainer(title: "效果预览",
                                   expanded: $previewExpanded) {
                previewBlock
            }
        }
        .navigationTitle("背景底色")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
    }

    private var previewBlock: some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        return VStack(alignment: .leading, spacing: 8) {
            Text("帖子标题预览效果")
                .font(settings.font(15, weight: .semibold))
                .foregroundColor(.primary)
            Text("在这里预览自定义背景底色与卡片层次、文字对比度。")
                .font(settings.font(13))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(theme.surfaceBackground,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(8)
        .background(theme.pageBackground,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(theme.borderColor, lineWidth: 0.7)
        )
    }

    /// 4 列 16 色色板网格（1.7：浅色护眼 + 深色暗夜一目了然）
    private var presetGrid: some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)
        return LazyVGrid(columns: cols, spacing: 14) {
            ForEach(AppSettings.pageBgPresets) { preset in
                presetButton(preset)
            }
        }
        .padding(.vertical, 4)
    }

    private func presetButton(_ preset: ChromeColorPreset) -> some View {
        let selected = settings.pageBackgroundHex
            .caseInsensitiveCompare(preset.hex) == .orderedSame
        let isDarkPreset = ["night", "oled", "charcoal", "midnight"].contains(preset.id)
        return Button {
            settings.pageBackgroundHex = preset.hex
            // 避免浅色模式下误选深色底色导致黑字不可读
            if isDarkPreset && settings.appearance != "dark" {
                settings.appearance = "dark"
            } else if !preset.hex.isEmpty && !isDarkPreset && settings.appearance == "dark" {
                settings.appearance = "light"
            }
        } label: {
            VStack(spacing: 6) {
                Circle()
                    .fill(preset.previewColor)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Circle().stroke(
                            selected ? settings.accent : Color.secondary.opacity(0.35),
                            lineWidth: selected ? 2.5 : 1)
                    )
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(isDarkPreset ? Color.white : settings.accent)
                        }
                    }
                Text(preset.name)
                    .font(.caption2)
                    .foregroundColor(selected ? settings.accent : Color.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 外观与主题中心（一键换主题套件 + 保留全部精细微调）
struct ThemeSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @State private var previewExpanded = true

    private var activeTheme: AppTheme {
        settings.resolvedTheme(dark: scheme == .dark)
    }

    var body: some View {
        List {
            // 1. 一键主题套件（同时切换色板 / 列表形态 / 材质 / 字体）
            Section {
                themeGrid
            } header: {
                Text("主题套件")
            } footer: {
                Text("切换主题会同步更新配色、容器风格、顶底栏与悬浮按钮材质以及推荐字体；下方仍可自由微调。")
            }

            // 1.5 独立列表排版模板（与主题自由组合）
            Section {
                templateGrid
            } header: {
                Text("列表排版模板")
            } footer: {
                Text("可与任意主题自由组合（共 80 种搭配），均保留标题、头像作者、时间、板块、阅读量与评论数。")
            }

            // 2. 基础外观（微调覆盖）
            Section {
                HStack {
                    Text("日夜模式")
                    Spacer()
                    Picker("日夜模式", selection: $settings.appearance) {
                        Text("随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("主题色")
                    HStack(spacing: 10) {
                        ForEach(Array(AppSettings.accents.enumerated()), id: \.offset) { i, item in
                            Button {
                                settings.accentIndex = i
                            } label: {
                                Circle().fill(item.1)
                                    .frame(width: 26, height: 26)
                                    .overlay(
                                        Circle().stroke(Color.primary,
                                                        lineWidth: settings.accentIndex == i ? 2.2 : 0)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.vertical, 2)

                Picker("字体风格", selection: $settings.fontName) {
                    Text("系统").tag("system")
                    Text("圆体").tag("rounded")
                    Text("衬线").tag("serif")
                    Text("等宽").tag("mono")
                }

                NavigationLink { PageBackgroundSettingsView() } label: {
                    HStack {
                        Text("背景底色")
                        Spacer()
                        Circle()
                            .fill(activeTheme.pageBackground)
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(Color.secondary.opacity(0.35), lineWidth: 1))
                        Text(settings.pageBackgroundHex.isEmpty ? "跟随主题" : "自定义")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("色彩与字体")
            }

            // 3. 排版与玻璃栏精细调整
            Section {
                NavigationLink { FontSizeSettingsView() } label: {
                    HStack {
                        Text("字体大小")
                        Spacer()
                        Text(verbatim: "\(Int((settings.clampedFontScale * 100).rounded()))%")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                NavigationLink { LayoutSizeSettingsView() } label: {
                    HStack {
                        Text("布局大小")
                        Spacer()
                        Text(verbatim: "\(Int((settings.layout * 100).rounded()))%")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                NavigationLink { ChromeBarSettingsView() } label: {
                    HStack {
                        Text("顶栏与底栏外观")
                        Spacer()
                        Text(settings.topChromeGlassStyle.title)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("排版与导航栏")
            }

            // 4. 一键恢复当前主题默认值
            Section {
                Button(role: .destructive) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        settings.resetToCurrentThemeDefaults()
                    }
                } label: {
                    HStack {
                        Spacer()
                        Text("恢复「\(settings.themeID.name)」默认外观")
                        Spacer()
                    }
                }
            }
        }
        .themedListBackground()
        .safeAreaInset(edge: .top, spacing: 0) {
            StickyPreviewContainer(title: "主题实时预览",
                                   expanded: $previewExpanded) {
                themePreviewCard
            }
        }
        .navigationTitle("外观与主题")
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
    }

    private var themeGrid: some View {
        let cols = [GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)]
        return LazyVGrid(columns: cols, spacing: 10) {
            ForEach(ThemeID.allCases) { item in
                themeCard(item)
            }
        }
        .padding(.vertical, 4)
    }

    private func themeCard(_ item: ThemeID) -> some View {
        let selected = settings.themeID == item
        let cardSurface = activeTheme.surfaceBackground
        return Button {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                settings.applyTheme(item)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: item.icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(selected ? .white : settings.accent)
                        .frame(width: 26, height: 26)
                        .background(
                            selected ? settings.accent : settings.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                    Spacer()
                    HStack(spacing: -4) {
                        ForEach(Array(item.previewColors.enumerated()), id: \.offset) { _, c in
                            Circle().fill(c)
                                .frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 0.6))
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(item.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? settings.accent.opacity(0.10) : cardSurface,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? settings.accent : activeTheme.borderColor,
                            lineWidth: selected ? 1.6 : 0.7)
            )
        }
        .buttonStyle(.plain)
    }

    private var templateGrid: some View {
        let cols = [GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)]
        return LazyVGrid(columns: cols, spacing: 10) {
            ForEach(FeedTemplate.allCases) { tpl in
                templateCard(tpl)
            }
        }
        .padding(.vertical, 4)
    }

    private func templateCard(_ tpl: FeedTemplate) -> some View {
        let selected = settings.feedTemplate == tpl
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                settings.feedTemplate = tpl
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: tpl.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(selected ? .white : settings.accent)
                    .frame(width: 26, height: 26)
                    .background(
                        selected ? settings.accent : settings.accent.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text(tpl.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(tpl.subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? settings.accent.opacity(0.10) : activeTheme.surfaceBackground,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? settings.accent : activeTheme.borderColor,
                            lineWidth: selected ? 1.6 : 0.7)
            )
        }
        .buttonStyle(.plain)
    }

    private var themePreviewCard: some View {
        let theme = activeTheme
        let previewCanvas: Color = {
            if settings.feedTemplate == .zhihu && theme.id == .liquid && !settings.hasCustomPageBackground {
                return theme.isDark
                    ? Color(red: 0.071, green: 0.071, blue: 0.071)
                    : Color(red: 0.965, green: 0.965, blue: 0.965)
            }
            if (settings.feedTemplate == .modernCard || settings.feedTemplate == .softCard)
                && theme.id == .liquid && !settings.hasCustomPageBackground {
                return theme.separatorColor
            }
            return theme.pageBackground
        }()
        return VStack(spacing: theme.id.usesClarityChrome ? 6 : 10) {
            if theme.id.usesClarityChrome {
                VStack(spacing: 0) {
                    HStack {
                        if theme.id != .clarity {
                            Text("新帖子")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundColor(.primary)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(theme.elevatedBackground, in: Capsule())
                        }
                        Spacer()
                        Text("NodeSeek")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(.primary)
                        Spacer()
                        if theme.id != .clarity {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.primary)
                                .frame(width: 19, height: 19)
                                .background(theme.elevatedBackground, in: Circle())
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 5)
                    HStack(spacing: 12) {
                        VStack(spacing: 2) {
                            Text("全部").font(.system(size: 9.5, weight: .semibold)).foregroundColor(.primary)
                            Capsule().fill(settings.accent).frame(width: 16, height: 2)
                        }
                        Text("日常").font(.system(size: 9.5)).foregroundColor(.secondary).padding(.bottom, 4)
                        Text("技术").font(.system(size: 9.5)).foregroundColor(.secondary).padding(.bottom, 4)
                        Text("情报").font(.system(size: 9.5)).foregroundColor(.secondary).padding(.bottom, 4)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    Divider().overlay(theme.dividerColor)
                }
                .padding(.top, 2)
            } else {
                // 模拟顶栏分类胶囊
                HStack(spacing: 10) {
                    Text("全部").font(settings.font(11)).foregroundColor(.primary.opacity(0.82))
                    Text("日常")
                        .font(settings.font(11, weight: .semibold))
                        .foregroundColor(settings.accent)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(settings.accent.opacity(0.14), in: Capsule())
                    Text("技术").font(settings.font(11)).foregroundColor(.primary.opacity(0.82))
                    Text("情报").font(settings.font(11)).foregroundColor(.primary.opacity(0.82))
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
                .chromeGlassCapsule(radius: 14, fallbackIntensity: 100, slot: .top)
            }

            // 模拟 2 条当前选中模板的列表项
            FeedTemplatePreviewSample(template: settings.feedTemplate, theme: theme)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(previewCanvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(theme.borderColor, lineWidth: 0.7)
        )
    }
}

