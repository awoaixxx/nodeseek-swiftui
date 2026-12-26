import SwiftUI

/// 抽奖帖信息：主楼里带本帖开奖链接
/// `/lucky?post={id}&time={毫秒}&count={中奖人数}&start={起始楼层}…` 时成立。
/// 链接里没有奖品名，奖品从正文的「奖品：xxx x2」行提取。
struct LotteryInfo {
    struct Prize: Identifiable {
        let id: Int
        var name: String
        var quantity: Int
    }
    var prizes: [Prize]
    var drawDate: Date?
    var url: URL
    /// 开奖链接参数，中奖名单按原站同一算法算（见
    /// LotteryRepository）：post/time/count/start/duplicate。
    var postID: Int
    var timeMs: Int64
    var count: Int
    var startFloor: Int
    /// duplicate=false 表示去重（原站参数语义反着写）。
    var removeDuplicates: Bool

    init?(detail d: PostDetail, fallbackTitle: String) {
        // 链接可能在 Markdown 原文、渲染文本或整段链接里
        let haystack = ([d.rawContent]
            + d.blocks.map { $0.text }
            + d.blocks.compactMap { $0.linkURL })
            .joined(separator: "\n")
            .replacingOccurrences(of: "&amp;", with: "&")

        var found: (url: URL, query: [String: String])?
        let linkPattern = #"/lucky\?[A-Za-z0-9_=&%.\-]+"#
        var from = haystack.startIndex
        while let r = haystack.range(of: linkPattern, options: .regularExpression,
                                     range: from..<haystack.endIndex) {
            from = r.upperBound
            guard let comps = URLComponents(string: NSConfig.base + haystack[r]),
                  let url = comps.url else { continue }
            var q: [String: String] = [:]
            for item in comps.queryItems ?? [] { q[item.name] = item.value }
            // 只认本帖的开奖链接，引用别人抽奖帖的不算；改过链接时取第一个
            if q["post"] == String(d.id) { found = (url, q); break }
        }
        guard let found else { return nil }
        url = found.url
        postID = d.id
        timeMs = found.query["time"].flatMap { Double($0) }
            .map { Int64($0.rounded()) } ?? 0
        drawDate = timeMs > 0
            ? Date(timeIntervalSince1970: Double(timeMs) / 1000) : nil
        count = max(1, found.query["count"].flatMap { Int($0) } ?? 1)
        startFloor = max(1, found.query["start"].flatMap { Int($0) } ?? 1)
        removeDuplicates = found.query["duplicate"] == "false"

        let lines = d.blocks.flatMap { $0.text.components(separatedBy: "\n") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t•*")) }
        func value(after pattern: String, in line: String) -> String? {
            guard let r = line.range(of: pattern, options: .regularExpression) else { return nil }
            let v = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        var items: [(name: String, quantity: Int?)] = []
        for line in lines {
            guard var name = value(after: #"^奖品[一二三四五六七八九十0-9]*\s*[:：]"#, in: line)
            else { continue }
            var quantity: Int?
            // 行尾的「x2」「×2」「*2」；要求前面不是字母数字，避免误切型号
            if let r = name.range(of: #"(?<![A-Za-z0-9])[xX×*]\s*[0-9]{1,4}\s*$"#,
                                  options: .regularExpression) {
                quantity = Int(name[r].filter { $0.isNumber })
                name = String(name[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if !name.isEmpty { items.append((name, quantity)) }
        }

        // 只有一种奖品且行尾没写数量：依次用「数量：N」行、链接的中奖人数
        let declared = lines.lazy
            .compactMap { value(after: #"^数量\s*[:：]"#, in: $0) }
            .compactMap { Int($0.prefix { $0.isNumber }) }
            .first
        let linkCount = count
        let single = items.count <= 1

        if items.isEmpty {
            // 没写「奖品：」行：用标题去掉「【抽奖】」一类前缀
            let title = d.title.isEmpty ? fallbackTitle : d.title
            let stripped = title.replacingOccurrences(
                of: #"^(\s*[\[【「(（][^\]】」)）]{0,6}(抽奖|开奖)[^\]】」)）]{0,6}[\]】」)）])+\s*"#,
                with: "", options: .regularExpression)
            items = [(stripped.isEmpty ? title : stripped, nil)]
        }
        prizes = items.enumerated().map { i, item in
            Prize(id: i, name: item.name,
                  quantity: item.quantity ?? (single ? (declared ?? linkCount) : 1))
        }
    }

    init(postID: Int, timeMs: Int64, count: Int, startFloor: Int,
         removeDuplicates: Bool, drawDate: Date?, url: URL, prizes: [Prize]) {
        self.postID = postID
        self.timeMs = timeMs
        self.count = count
        self.startFloor = startFloor
        self.removeDuplicates = removeDuplicates
        self.drawDate = drawDate
        self.url = url
        self.prizes = prizes
    }
}

/// 主楼底部的抽奖卡片：礼物图标 + 奖品内容 + 数量。
/// 开奖后显示「已开奖」徽标和中奖用户（头像+用户名+楼层，
/// 点进软件内部主页）；名单从原站开奖页真实抓取，抓不到
/// 显示加载/重试，不显示假名单。
struct LotteryCard: View {
    var info: LotteryInfo
    var postTitle: String = ""
    /// 中奖用户点进内部主页（详情根单一 navigationDestination）。
    var onMention: ((Int, String) -> Void)? = nil
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @State private var showPage = false
    @State private var winners: [LotteryWinner]?
    @State private var loadingWinners = false
    @State private var winnersFailed = false
    @State private var winnersFailReason: String?
    @State private var retryTick = 0
    @State private var now = Date()
    @Environment(\.scenePhase) private var scenePhase

    private var isDrawn: Bool {
        guard let date = info.drawDate else { return winners != nil }
        return date <= now
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(info.prizes) { prize in
                HStack(spacing: 12) {
                    Image(systemName: "gift.fill")
                        .font(.system(size: 24))
                        .foregroundColor(.white)
                        .frame(width: 52, height: 52)
                        .background(LinearGradient(colors: [settings.accent, settings.accent.opacity(0.75)],
                                                   startPoint: .topLeading,
                                                   endPoint: .bottomTrailing))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityHidden(true)
                    Text(prize.name)
                        .font(settings.font(15, weight: .semibold))
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text(verbatim: "×\(prize.quantity)")
                        .font(settings.font(17, weight: .bold))
                        .foregroundColor(settings.accent)
                        .fixedSize()
                }
            }
            Divider()
            // drawDate 缺失也展示名单区：加载/失败重试不被隐藏。
            if isDrawn || info.drawDate == nil {
                drawnSection
            }
            HStack(spacing: 8) {
                if isDrawn {
                    Text("已开奖")
                        .font(settings.font(12, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(settings.accent)
                        .clipShape(Capsule())
                }
                if let date = info.drawDate {
                    Text(verbatim: "开奖时间 \(Self.format(date))")
                        .font(settings.font(13))
                        .foregroundColor(.secondary)
                } else {
                    Text("开奖时间未知")
                        .font(settings.font(13))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Button("查看开奖") { showPage = true }
                    .font(settings.font(14, weight: .semibold))
                    .foregroundColor(settings.accent)
                    .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(settings.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: $showPage) {
            NavigationStack {
                SiteWebPageView(title: "开奖", url: info.url)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showPage = false }
                        }
                    }
            }
        }
        .task(id: "\(info.url.absoluteString)#\(retryTick)") {
            let tick = retryTick
            // 还没到开奖时间：等到点再抓（最多等 1 小时内的一次，
            // 更久的靠回前台/下次进详情刷新），不提前误报已开奖。
            if let date = info.drawDate, date > Date() {
                let wait = date.timeIntervalSinceNow
                guard wait <= 3600 else { return }
                try? await Task.sleep(nanoseconds: UInt64(max(0, wait + 2) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                now = Date()
            }
            guard winners == nil else { return }
            loadingWinners = true
            winnersFailed = false
            winnersFailReason = nil
            do {
                let result = try await LotteryRepository().winners(info: info)
                guard tick == retryTick, !Task.isCancelled else {
                    if tick == retryTick { loadingWinners = false }
                    return
                }
                winners = result
                LotteryNotifyStore.shared.evaluateWinners(
                    info: info,
                    postTitle: postTitle,
                    winners: result,
                    currentUser: session.currentUser
                )
            } catch {
                if tick == retryTick, !Task.isCancelled {
                    winnersFailed = true
                    winnersFailReason = (error as? LotteryError)?.message
                }
            }
            if tick == retryTick { loadingWinners = false }
        }
        .onChange(of: scenePhase) { _, phase in
            // 回前台刷新：>1 小时未等到的开奖、或后台期间已开奖，
            // 在此重新判定并抓名单。
            guard phase == .active else { return }
            now = Date()
            if winners == nil, !loadingWinners,
               info.drawDate == nil || info.drawDate! <= now {
                retryTick += 1
            }
        }
    }

    @ViewBuilder
    private var drawnSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("中奖用户")
                .font(settings.font(14, weight: .bold))
                .foregroundColor(settings.accent)
            if let winners {
                if winners.isEmpty {
                    Text("暂无中奖名单")
                        .font(settings.font(13))
                        .foregroundColor(.secondary)
                }
                ForEach(winners) { w in
                    HStack(spacing: 10) {
                        Text(verbatim: String(w.rank))
                            .font(settings.font(14, weight: .bold))
                            .foregroundColor(settings.accent)
                            .frame(width: 24, alignment: .leading)
                        UserProfileTap(uid: w.uid, name: w.name, onTap: onMention) {
                            AvatarView(uid: w.uid, pageURL: w.avatarURL,
                                       size: 34, name: w.name)
                        }
                        UserProfileTap(uid: w.uid, name: w.name, onTap: onMention) {
                            Text(w.name)
                                .font(settings.font(15, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        if let note = w.note {
                            Text(verbatim: "（\(note)）")
                                .font(settings.font(12))
                                .foregroundColor(.red)
                                .fixedSize()
                        }
                        Spacer(minLength: 8)
                        if let floor = w.floor {
                            Text(verbatim: "\(floor)楼")
                                .font(settings.font(13))
                                .foregroundColor(.secondary)
                                .fixedSize()
                        }
                    }
                }
            } else if loadingWinners {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载中奖名单…")
                        .font(settings.font(13))
                        .foregroundColor(.secondary)
                }
            } else if winnersFailed {
                HStack(spacing: 8) {
                    Text(winnersFailReason ?? "中奖名单加载失败")
                        .font(settings.font(13))
                        .foregroundColor(.secondary)
                    Button("重试") { retryTick += 1 }
                        .font(settings.font(13, weight: .semibold))
                        .foregroundColor(settings.accent)
                        .buttonStyle(.plain)
                }
            } else if info.drawDate == nil {
                Text("开奖时间未知，正在尝试加载中奖名单…")
                    .font(settings.font(13))
                    .foregroundColor(.secondary)
            }
        }
    }

    private static func format(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: date)
    }
}

/// 方案 A：屏幕居中液态毛玻璃「发起抽奖」浮窗（替代原 sheet+Form）。
/// 配置项与保存逻辑与原 CreateLotterySheet 一致：奖品数目/起始楼层
/// （步进 + 直接输入）、开奖时间（快捷胶囊 + DatePicker）、楼层去重、
/// 开奖链接预览；已有本帖开奖链接时预填其参数并替换旧链接（多余的
/// 同帖链接一并移除），rawContent 为空拦截防清空，失败在浮窗内显示
/// 真实错误不假装成功。浮窗内容可滚动 + 按安全区居中，数字键盘弹出
/// 时上移/可滚，不遮挡输入与「确定并保存」。
struct LotteryCreateModalView: View {
    let detail: PostDetail
    let fallbackRank: Int
    var onCancel: () -> Void
    var onSaved: () -> Void

    @EnvironmentObject var settings: AppSettings
    @State private var prizeCount: Int
    @State private var startFloor: Int
    @State private var drawDate: Date
    @State private var removeDuplicates: Bool
    @State private var showURLPreview = false
    @State private var activePreset: String?
    @State private var applyingPreset = false
    @State private var submitting = false
    @State private var errorMessage: String?

    init(detail: PostDetail, fallbackRank: Int,
         onCancel: @escaping () -> Void, onSaved: @escaping () -> Void) {
        self.detail = detail
        self.fallbackRank = fallbackRank
        self.onCancel = onCancel
        self.onSaved = onSaved
        // 已有开奖链接预填其参数；无则沿用原默认（1 / 1 / 24 小时后 / 去重）。
        let existing = LotteryInfo(detail: detail, fallbackTitle: detail.title)
        _prizeCount = State(initialValue: existing?.count ?? 1)
        _startFloor = State(initialValue: existing?.startFloor ?? 1)
        if let d = existing?.drawDate, d > Date() {
            _drawDate = State(initialValue: d)
            _activePreset = State(initialValue: nil)
        } else {
            _drawDate = State(initialValue: Self.defaultDrawDate())
            _activePreset = State(initialValue: "24h")
        }
        _removeDuplicates = State(initialValue: existing?.removeDuplicates ?? true)
    }

    private static func defaultDrawDate() -> Date {
        let target = Date().addingTimeInterval(24 * 3600)
        let cal = Calendar.current
        return cal.date(bySetting: .second, value: 0, of: target) ?? target
    }

    /// 生成 NodeSeek 官方开奖链接（time 为毫秒级 Unix 时间戳）。
    /// duplicate 参数语义与直觉相反：false = 去重，true = 不去重，
    /// 与 LotteryInfo 解析规则一致。
    private var luckyURLString: String {
        let timeMs = Int64((drawDate.timeIntervalSince1970 * 1000).rounded())
        let count = max(1, prizeCount)
        let start = max(1, startFloor)
        let dup = removeDuplicates ? "false" : "true"
        return "\(NSConfig.base)/lucky?post=\(detail.id)&time=\(timeMs)&count=\(count)&start=\(start)&duplicate=\(dup)"
    }

    private var canSubmit: Bool {
        !submitting && prizeCount >= 1 && startFloor >= 1
    }

    /// 正文里已有的本帖开奖链接（Markdown 链接或裸链接）范围，
    /// 按出现顺序返回；只认 post 参数等于本帖 id 的链接，
    /// 引用别人抽奖帖的链接不算、不会被替换。
    private func existingLuckyRanges(in content: String) -> [Range<String.Index>] {
        let pattern = #"(\[[^\]]*\]\()?(https?://www\.nodeseek\.com)?/lucky\?[A-Za-z0-9_=&%.\-]+\)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = content as NSString
        var ranges: [Range<String.Index>] = []
        for m in regex.matches(in: content,
                               range: NSRange(location: 0, length: ns.length)) {
            let text = ns.substring(with: m.range)
            guard let q = text.range(of: "?") else { continue }
            let query = text[q.upperBound...].trimmingCharacters(
                in: CharacterSet(charactersIn: ")"))
            let isThisPost = query.split(separator: "&").contains {
                $0 == "post=\(detail.id)"
            }
            guard isThisPost, let r = Range(m.range, in: content) else { continue }
            ranges.append(r)
        }
        return ranges
    }

    private var hasExistingLottery: Bool {
        !existingLuckyRanges(in: detail.rawContent).isEmpty
    }

    var body: some View {
        ZStack {
            // 背景暗色遮罩：点外部收起（保存中不可收起）
            Color.black.opacity(0.36)
                .ignoresSafeArea()
                .onTapGesture { if !submitting { onCancel() } }

            // 可滚动居中：键盘弹出缩小安全区后浮窗上移，
            // 内容超出可滚，确定按钮不被键盘遮挡。
            GeometryReader { geo in
                ScrollView(.vertical, showsIndicators: false) {
                    card
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: geo.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture { if !submitting { onCancel() } }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .transition(.opacity)
    }

    private var card: some View {
        VStack(spacing: 14) {
            // 顶部标题栏
            HStack(spacing: 10) {
                Image(systemName: "gift.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(
                        LinearGradient(colors: [.orange, .red],
                                       startPoint: .topLeading,
                                       endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text("发起抽奖").font(settings.font(17, weight: .bold))
                    Text(hasExistingLottery
                         ? "将替换本帖现有开奖链接"
                         : "生成官方开奖链接并写入主楼")
                        .font(settings.font(11)).foregroundColor(.secondary)
                }
                Spacer()
                Button { if !submitting { onCancel() } } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.secondary)
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(submitting)
                .accessibilityLabel("关闭")
            }

            // 双列数字卡：奖品数目 & 起始楼层（步进 + 直接输入）
            HStack(spacing: 10) {
                stepperTile(title: "奖品数目", value: $prizeCount, maxVal: 999)
                stepperTile(title: "起始楼层", value: $startFloor, maxVal: 99999)
            }

            // 开奖时间卡：快捷胶囊 + DatePicker
            VStack(alignment: .leading, spacing: 10) {
                Label("开奖时间", systemImage: "clock")
                    .font(settings.font(13, weight: .semibold))
                    .foregroundColor(.secondary)
                HStack(spacing: 6) {
                    presetChip(id: "1h", title: "1小时后") {
                        drawDate = Date().addingTimeInterval(3600)
                    }
                    presetChip(id: "tonight", title: "今晚20点") {
                        drawDate = nextEightPM()
                    }
                    presetChip(id: "24h", title: "24小时后") {
                        drawDate = Self.defaultDrawDate()
                    }
                    presetChip(id: "3d", title: "3天后") {
                        drawDate = Date().addingTimeInterval(86400 * 3)
                    }
                }
                DatePicker("开奖时间", selection: $drawDate, in: Date()...,
                           displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .datePickerStyle(.compact)
                    .environment(\.locale, Locale(identifier: "zh_CN"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onChange(of: drawDate) { _, _ in
                        // 手动调整时间取消快捷态高亮（快捷胶囊触发的不算）
                        if applyingPreset { applyingPreset = false }
                        else { activePreset = nil }
                    }
            }
            .padding(12)
            .background(Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            // 楼层去重开关卡
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("楼层去重").font(settings.font(14, weight: .semibold))
                    Text("同一用户多次回复仅计一次")
                        .font(settings.font(11)).foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: $removeDuplicates)
                    .labelsHidden().tint(settings.accent)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            // 可折叠开奖链接预览
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showURLPreview.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "link").font(.system(size: 12))
                        Text("开奖链接预览")
                            .font(settings.font(12, weight: .medium))
                        Spacer()
                        Image(systemName: showURLPreview
                              ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                if showURLPreview {
                    Text(luckyURLString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 10,
                                                         style: .continuous))
                }
            }
            .padding(.horizontal, 4)

            if let errorMessage {
                Text(errorMessage)
                    .font(settings.font(13)).foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 底部双按钮
            HStack(spacing: 10) {
                Button { onCancel() } label: {
                    Text("取消")
                        .font(settings.font(15, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 14,
                                                         style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(submitting)

                Button { Task { await submitLottery() } } label: {
                    HStack(spacing: 6) {
                        if submitting {
                            ProgressView().tint(.white).scaleEffect(0.85)
                        }
                        Text(submitting ? "保存中…" : "确定并保存")
                            .font(settings.font(15, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity).frame(height: 44)
                    .background(settings.accent,
                                in: RoundedRectangle(cornerRadius: 14,
                                                     style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: 344)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous)
            .stroke(Color.white.opacity(0.28), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.22), radius: 28, y: 12)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        // 点卡片本体不穿透到遮罩收起
        .onTapGesture {}
        .transition(.scale(scale: 0.94).combined(with: .opacity))
    }

    private func stepperTile(title: String, value: Binding<Int>,
                             maxVal: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(settings.font(12, weight: .medium))
                .foregroundColor(.secondary)
            HStack(spacing: 4) {
                Button {
                    if value.wrappedValue > 1 { value.wrappedValue -= 1 }
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 9,
                                                         style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(value.wrappedValue <= 1)
                .accessibilityLabel("\(title)减少")

                TextField("1", value: value, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.center)
                    .font(settings.font(18, weight: .bold))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)
                    .onChange(of: value.wrappedValue) { _, v in
                        if v < 1 { value.wrappedValue = 1 }
                        if v > maxVal { value.wrappedValue = maxVal }
                    }

                Button {
                    if value.wrappedValue < maxVal { value.wrappedValue += 1 }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 9,
                                                         style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(value.wrappedValue >= maxVal)
                .accessibilityLabel("\(title)增加")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func presetChip(id: String, title: String,
                            action: @escaping () -> Void) -> some View {
        let selected = activePreset == id
        return Button {
            activePreset = id
            applyingPreset = true
            action()
        } label: {
            Text(title)
                .font(settings.font(11, weight: selected ? .semibold : .medium))
                .foregroundColor(selected ? .white : .primary)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .background(selected ? settings.accent
                                     : Color.primary.opacity(0.07),
                            in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func nextEightPM() -> Date {
        let cal = Calendar.current
        let now = Date()
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour = 20; comps.minute = 0; comps.second = 0
        let today8 = cal.date(from: comps) ?? now.addingTimeInterval(3600)
        return today8 > now
            ? today8
            : (cal.date(byAdding: .day, value: 1, to: today8)
               ?? now.addingTimeInterval(86400))
    }

    private func submitLottery() async {
        let trimmed = detail.rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "未获取到原帖正文，为避免覆盖原内容已取消保存，请先刷新帖子后再试。"
            return
        }
        guard drawDate > Date() else {
            errorMessage = "开奖时间不能早于当前时间，请重新选择。"
            return
        }
        guard !submitting else { return }

        submitting = true
        errorMessage = nil
        defer { submitting = false }

        let linkMarkdown = "[开奖链接](\(luckyURLString))"
        let updatedContent: String
        let existing = existingLuckyRanges(in: trimmed)
        if existing.isEmpty {
            updatedContent = "\(trimmed)\n\n\(linkMarkdown)"
        } else {
            // 替换第一个旧链接、移除其余同帖开奖链接，防叠加
            var result = trimmed
            for (i, range) in existing.enumerated().reversed() {
                result.replaceSubrange(range, with: i == 0 ? linkMarkdown : "")
            }
            updatedContent = result
                .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n",
                                      options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        do {
            try await ActionRepository().editDiscussion(
                postID: detail.id,
                title: detail.title,
                content: updatedContent,
                category: Category.fromSlug(detail.categorySlug) ?? .daily,
                rank: detail.requiredLevel ?? fallbackRank
            )
            onCancel()
            onSaved()
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 抽奖 / 开奖 / 中奖本地通知中心

enum LotteryNotificationKind: String, Codable, Hashable {
    case discovered   // 发现包含开奖链接的帖子
    case participated // 参与抽奖后的开奖通知
    case won          // 中奖通知

    var title: String {
        switch self {
        case .discovered:   return "抽奖通知"
        case .participated: return "开奖通知"
        case .won:          return "中奖通知"
        }
    }

    var muteKey: String {
        switch self {
        case .discovered:   return AppSettings.muteKeyLotteryDiscovery
        case .participated: return AppSettings.muteKeyLotteryDraw
        case .won:          return AppSettings.muteKeyLotteryWin
        }
    }

    var icon: String {
        switch self {
        case .discovered:   return "gift.fill"
        case .participated: return "clock.badge.checkmark.fill"
        case .won:          return "trophy.fill"
        }
    }
}

struct LotteryNotificationItem: Identifiable, Codable, Hashable {
    var id: String
    var kind: LotteryNotificationKind
    var postID: Int
    var postTitle: String
    var prizeText: String
    var drawDate: Date?
    var luckyURL: String
    var timeMs: Int64
    var count: Int
    var startFloor: Int
    var removeDuplicates: Bool
    var createdAt: Date
    var unread: Bool
    var winnerRank: Int?
    var winnerFloor: Int?
    var notifiedDrawn: Bool = false
    var notifiedWon: Bool = false

    var asLotteryInfo: LotteryInfo? {
        guard let url = URL(string: luckyURL) else { return nil }
        return LotteryInfo(
            postID: postID,
            timeMs: timeMs,
            count: count,
            startFloor: startFloor,
            removeDuplicates: removeDuplicates,
            drawDate: drawDate,
            url: url,
            prizes: [LotteryInfo.Prize(id: 0, name: prizeText, quantity: count)]
        )
    }
}

@MainActor
final class LotteryNotifyStore: ObservableObject {
    static let shared = LotteryNotifyStore()

    @Published private(set) var items: [LotteryNotificationItem] = []

    private let storageKey = "local.lotteryNotifications.v1"
    private let scannedKey = "local.lotteryScannedPostIDs.v1"
    private var scannedPostIDs: Set<Int> = []
    private var isScanning = false
    private var isCheckingDue = false

    private init() {
        load()
    }

    func items(for kind: LotteryNotificationKind) -> [LotteryNotificationItem] {
        items.filter { $0.kind == kind }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func unreadCount(for kind: LotteryNotificationKind) -> Int {
        items.filter { $0.kind == kind && $0.unread }.count
    }

    func totalUnmutedUnread(settings: AppSettings) -> Int {
        var total = 0
        for kind in [LotteryNotificationKind.discovered, .participated, .won] {
            if !settings.isThreadMuted(kind.muteKey) {
                total += unreadCount(for: kind)
            }
        }
        return total
    }

    func markRead(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }), items[idx].unread else { return }
        items[idx].unread = false
        save()
        NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
    }

    func markAllRead(for kind: LotteryNotificationKind? = nil) {
        var changed = false
        for idx in items.indices {
            if kind == nil || items[idx].kind == kind {
                if items[idx].unread {
                    items[idx].unread = false
                    changed = true
                }
            }
        }
        if changed {
            save()
            NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
        }
    }

    func remove(id: String) {
        let before = items.count
        items.removeAll { $0.id == id }
        if items.count != before {
            save()
            NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
        }
    }

    private func prizeSummary(from info: LotteryInfo, fallbackTitle: String) -> String {
        let names = info.prizes.map { $0.quantity > 1 ? "\($0.name) ×\($0.quantity)" : $0.name }
        let joined = names.joined(separator: "、")
        return joined.isEmpty ? fallbackTitle : joined
    }

    /// 发现含有开奖链接的帖子时推送到「抽奖通知」。
    func recordDiscovery(info: LotteryInfo, postTitle: String, notifyLocal: Bool = true) {
        scannedPostIDs.insert(info.postID)
        let id = "disc-\(info.postID)"
        let prize = prizeSummary(from: info, fallbackTitle: postTitle)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].postTitle = postTitle.isEmpty ? items[idx].postTitle : postTitle
            items[idx].prizeText = prize
            items[idx].drawDate = info.drawDate
            items[idx].luckyURL = info.url.absoluteString
            items[idx].timeMs = info.timeMs
            items[idx].count = info.count
            items[idx].startFloor = info.startFloor
            items[idx].removeDuplicates = info.removeDuplicates
            save()
            return
        }
        let item = LotteryNotificationItem(
            id: id,
            kind: .discovered,
            postID: info.postID,
            postTitle: postTitle.isEmpty ? "抽奖帖 #\(info.postID)" : postTitle,
            prizeText: prize,
            drawDate: info.drawDate,
            luckyURL: info.url.absoluteString,
            timeMs: info.timeMs,
            count: info.count,
            startFloor: info.startFloor,
            removeDuplicates: info.removeDuplicates,
            createdAt: Date(),
            unread: true,
            winnerRank: nil,
            winnerFloor: nil
        )
        items.insert(item, at: 0)
        trimAndSave()
        NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
        if notifyLocal {
            NotifyService.pushIfAllowed(
                muteKey: LotteryNotificationKind.discovered.muteKey,
                title: "发现新抽奖",
                body: "\(item.postTitle)"
            )
        }
    }

    /// 参与抽奖（在含开奖链接的帖子发表回复）后，在消息列表添加「开奖通知」。
    func recordParticipation(info: LotteryInfo, postTitle: String) {
        let id = "part-\(info.postID)"
        let prize = prizeSummary(from: info, fallbackTitle: postTitle)
        let alreadyDrawn = (info.drawDate.map { $0 <= Date() } ?? false)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].postTitle = postTitle.isEmpty ? items[idx].postTitle : postTitle
            items[idx].prizeText = prize
            items[idx].drawDate = info.drawDate
            items[idx].luckyURL = info.url.absoluteString
            items[idx].timeMs = info.timeMs
            items[idx].count = info.count
            items[idx].startFloor = info.startFloor
            items[idx].removeDuplicates = info.removeDuplicates
            items[idx].createdAt = Date()
            save()
            return
        }
        let item = LotteryNotificationItem(
            id: id,
            kind: .participated,
            postID: info.postID,
            postTitle: postTitle.isEmpty ? "抽奖帖 #\(info.postID)" : postTitle,
            prizeText: prize,
            drawDate: info.drawDate,
            luckyURL: info.url.absoluteString,
            timeMs: info.timeMs,
            count: info.count,
            startFloor: info.startFloor,
            removeDuplicates: info.removeDuplicates,
            createdAt: Date(),
            unread: true,
            winnerRank: nil,
            winnerFloor: nil,
            notifiedDrawn: alreadyDrawn,
            notifiedWon: false
        )
        items.insert(item, at: 0)
        trimAndSave()
        NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
    }

    /// 核对中奖名单：如当前用户中奖，直接添加「中奖通知」并推送本地消息。
    func evaluateWinners(info: LotteryInfo, postTitle: String,
                         winners: [LotteryWinner], currentUser: NSUser?) {
        let resolvedTitle = postTitle.isEmpty ? (items.first { $0.postID == info.postID }?.postTitle ?? "抽奖帖 #\(info.postID)") : postTitle
        let prize = prizeSummary(from: info, fallbackTitle: resolvedTitle)

        // 更新已参与记录的开奖状态
        if let idx = items.firstIndex(where: { $0.id == "part-\(info.postID)" }) {
            if !items[idx].notifiedDrawn {
                items[idx].notifiedDrawn = true
                items[idx].unread = true
                items[idx].createdAt = Date()
                save()
                NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
                NotifyService.pushIfAllowed(
                    muteKey: LotteryNotificationKind.participated.muteKey,
                    title: "抽奖已开奖",
                    body: resolvedTitle
                )
            }
        }

        guard let user = currentUser else { return }
        let myUID = user.uid
        let myName = user.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let myDisplay = user.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let matched = winners.first(where: { w in
            if myUID > 0, w.uid == myUID { return true }
            let wn = w.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !wn.isEmpty && (wn == myName || wn == myDisplay)
        }) else { return }

        let winID = "win-\(info.postID)"
        if items.contains(where: { $0.id == winID && $0.notifiedWon }) { return }
        if let idx = items.firstIndex(where: { $0.id == winID }) {
            items[idx].notifiedWon = true
            items[idx].unread = true
            items[idx].winnerRank = matched.rank
            items[idx].winnerFloor = matched.floor
            items[idx].createdAt = Date()
        } else {
            let winItem = LotteryNotificationItem(
                id: winID,
                kind: .won,
                postID: info.postID,
                postTitle: resolvedTitle,
                prizeText: prize,
                drawDate: info.drawDate,
                luckyURL: info.url.absoluteString,
                timeMs: info.timeMs,
                count: info.count,
                startFloor: info.startFloor,
                removeDuplicates: info.removeDuplicates,
                createdAt: Date(),
                unread: true,
                winnerRank: matched.rank,
                winnerFloor: matched.floor,
                notifiedDrawn: true,
                notifiedWon: true
            )
            items.insert(winItem, at: 0)
        }
        if let pIdx = items.firstIndex(where: { $0.id == "part-\(info.postID)" }) {
            items[pIdx].notifiedWon = true
        }
        trimAndSave()
        NotificationCenter.default.post(name: .nsUnreadDidChange, object: nil)
        let floorPart = matched.floor.map { " · \($0)楼" } ?? ""
        NotifyService.pushIfAllowed(
            muteKey: LotteryNotificationKind.won.muteKey,
            title: "恭喜你中奖了！",
            body: "\(prize)（第\(matched.rank)名\(floorPart)）"
        )
    }

    /// 定期检查已到开奖时间但尚未核对结果的参与抽奖帖。
    func checkDueLotteries(currentUser: NSUser?) async {
        guard !isCheckingDue else { return }
        isCheckingDue = true
        defer { isCheckingDue = false }

        let now = Date()
        let due = items.filter {
            $0.kind == .participated && !$0.notifiedWon && ($0.drawDate == nil || $0.drawDate! <= now)
        }
        for item in due.prefix(5) {
            guard !Task.isCancelled, let info = item.asLotteryInfo else { continue }
            if let winners = try? await LotteryRepository().winners(info: info) {
                evaluateWinners(info: info, postTitle: item.postTitle, winners: winners, currentUser: currentUser)
            }
        }
    }

    /// 礼貌扫描新帖中是否包含开奖链接（限制单次并发与数量，避免触发站点风控）。
    func scanRecentPosts(_ posts: [PostSummary]) async {
        guard AppSettings.shared.notifyLottery, !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        let keywords = ["抽奖", "开奖", "lucky", "福利", "免费送", "赠", "白嫖", "抽个", "抽一"]
        let unseen = posts.filter { !scannedPostIDs.contains($0.id) }
        guard !unseen.isEmpty else { return }

        // 优先扫描标题含抽奖关键词的新帖，其次扫描少量最新未读帖以捕捉标题未写关键词的抽奖帖
        let likely = unseen.filter { p in
            let lower = p.title.lowercased()
            return keywords.contains { lower.contains($0) }
        }
        let others = unseen.filter { p in
            let lower = p.title.lowercased()
            return !keywords.contains { lower.contains($0) }
        }
        let batch = Array((likely + others).prefix(6))
        guard !batch.isEmpty else { return }

        for p in batch {
            guard !Task.isCancelled else { break }
            scannedPostIDs.insert(p.id)
            if let detail = try? await PostRepository().detail(id: p.id, page: 1),
               let info = LotteryInfo(detail: detail, fallbackTitle: p.title) {
                recordDiscovery(info: info, postTitle: detail.title.isEmpty ? p.title : detail.title)
            }
        }
        saveScanned()
    }

    private func trimAndSave() {
        if items.count > 200 {
            items = Array(items.sorted { $0.createdAt > $1.createdAt }.prefix(200))
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
        saveScanned()
    }

    private func saveScanned() {
        UserDefaults.standard.set(Array(scannedPostIDs.sorted().suffix(800)), forKey: scannedKey)
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([LotteryNotificationItem].self, from: data) {
            items = decoded
        }
        if let ids = UserDefaults.standard.array(forKey: scannedKey) as? [Int] {
            scannedPostIDs = Set(ids)
        }
    }
}

/// 消息列表二级页：抽奖通知 / 开奖通知 / 中奖通知
struct LotteryNotificationListView: View {
    let kind: LotteryNotificationKind
    @ObservedObject private var store = LotteryNotifyStore.shared
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @State private var selectedPostID: Int?

    private var rows: [LotteryNotificationItem] {
        store.items(for: kind)
    }

    private var isMuted: Bool {
        settings.isThreadMuted(kind.muteKey)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows) { item in
                    rowView(item)
                    Divider().padding(.leading, 68)
                }
                if rows.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: kind.icon)
                            .font(.system(size: 32))
                            .foregroundColor(.secondary.opacity(0.55))
                        Text(emptyText)
                            .font(settings.font(14))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                }
            }
        }
        .refreshable {
            await store.checkDueLotteries(currentUser: session.currentUser)
        }
        .appPageBackground()
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .hidesBottomBar()
        .glassBackButton()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 8) {
                    if rows.contains(where: { $0.unread }) {
                        Button("已读") {
                            store.markAllRead(for: kind)
                        }
                        .font(settings.font(13, weight: .semibold))
                    }
                    Button {
                        settings.toggleThreadMuted(kind.muteKey)
                    } label: {
                        Image(systemName: isMuted ? "bell.slash.fill" : "bell.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(isMuted ? .secondary : settings.accent)
                    }
                    .accessibilityLabel(isMuted ? "取消免打扰" : "消息免打扰")
                }
            }
        }
        .navigationDestination(item: $selectedPostID) { pid in
            PostDetailView(
                summary: PostSummary(
                    id: pid, title: "", author: "", authorUID: nil,
                    avatarURL: nil, level: nil, timeText: "", category: "",
                    views: 0, comments: 0, countsKnown: false)
            )
        }
        .task {
            if kind == .participated {
                await store.checkDueLotteries(currentUser: session.currentUser)
            }
        }
    }

    private var emptyText: String {
        switch kind {
        case .discovered:   return "暂无含有开奖链接的抽奖帖通知"
        case .participated: return "参与抽奖帖回复后，开奖通知会显示在这里"
        case .won:          return "暂未收到中奖通知，祝你好运"
        }
    }

    private func rowView(_ item: LotteryNotificationItem) -> some View {
        let iconColor: Color = kind == .won ? .orange : (kind == .participated ? .blue : .red)
        return HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(iconColor.opacity(0.14))
                    .frame(width: 42, height: 42)
                Image(systemName: kind.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(iconColor)
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if item.unread {
                        Circle()
                            .fill(isMuted ? Color.secondary.opacity(0.5) : Color.red)
                            .frame(width: 7, height: 7)
                    }
                    Text(item.postTitle)
                        .font(settings.font(15, weight: item.unread ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Text(relativeTime(item.createdAt))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize()
                }
                Text(subtitle(for: item))
                    .font(settings.font(13))
                    .foregroundColor(kind == .won ? .orange : .secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            store.markRead(id: item.id)
            selectedPostID = item.postID
        }
        .contextMenu {
            Button(role: .destructive) {
                store.remove(id: item.id)
            } label: {
                Label("删除通知", systemImage: "trash")
            }
        }
    }

    private func subtitle(for item: LotteryNotificationItem) -> String {
        if kind == .won {
            let rank = item.winnerRank.map { "第 \($0) 名" } ?? "已中奖"
            let floor = item.winnerFloor.map { " · \($0) 楼" } ?? ""
            return "恭喜中奖：\(item.prizeText)（\(rank)\(floor)）"
        }
        let drawText: String
        if let date = item.drawDate {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日 HH:mm"
            drawText = date <= Date() ? "已开奖" : "开奖时间 \(f.string(from: date))"
        } else {
            drawText = "含开奖链接"
        }
        return "奖品：\(item.prizeText) · \(drawText)"
    }

    private func relativeTime(_ date: Date) -> String {
        let diff = Int(Date().timeIntervalSince(date))
        if diff < 60 { return "刚刚" }
        if diff < 3600 { return "\(diff / 60)分钟前" }
        if diff < 86400 { return "\(diff / 3600)小时前" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M/d"
        return f.string(from: date)
    }
}
