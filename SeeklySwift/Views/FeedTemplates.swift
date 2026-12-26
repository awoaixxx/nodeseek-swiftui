import SwiftUI
import UIKit

/// 统一信息流帖子行入口：根据用户选择的 `FeedTemplate` 分发到 8 套
/// 独立排版模板，全部完整保留标题、头像/作者、发布时间、板块、阅读量、评论数。
struct FeedPostRow: View {
    var post: PostSummary
    var isRead: Bool? = nil
    var titleLines: Int = 3
    var showAuthor: Bool = true
    var onOpen: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var settings: AppSettings

    private var readFlag: Bool {
        isRead ?? LocalStore.shared.readIDs.contains(post.id)
    }

    var body: some View {
        let theme = settings.resolvedTheme(dark: scheme == .dark)
        switch settings.feedTemplate {
        case .clarity:
            attachInteractions {
                ClarityPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                               showAuthor: showAuthor, theme: theme)
            }
        case .zhihu:
            attachInteractions {
                ZhihuPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                             showAuthor: showAuthor, theme: theme)
            }
        case .calm:
            attachInteractions {
                CalmPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                            showAuthor: showAuthor, theme: theme)
            }
        case .splitMeta:
            attachInteractions {
                SplitMetaPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                                 showAuthor: showAuthor, theme: theme)
            }
        case .softCard:
            attachInteractions {
                SoftCardPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                                showAuthor: showAuthor, theme: theme)
            }
        case .editorial:
            attachInteractions {
                EditorialPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                                 showAuthor: showAuthor, theme: theme)
            }
        case .modernCard:
            attachInteractions {
                ModernCardPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                                  showAuthor: showAuthor, theme: theme)
            }
        case .compactBoard:
            attachInteractions {
                CompactBoardPostRow(post: post, isRead: readFlag, titleLines: titleLines,
                                    showAuthor: showAuthor, theme: theme)
            }
        case .timeline:
            attachInteractions {
                TimelinePostRow(post: post, isRead: readFlag, titleLines: titleLines,
                                showAuthor: showAuthor, theme: theme)
            }
        case .classic:
            PostRow(post: post, titleLines: titleLines, showAuthor: showAuthor,
                    isRead: readFlag, onOpen: onOpen)
                .themedFeedRow()
        }
    }

    private func attachInteractions<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .contentShape(Rectangle())
            .onTapGesture { onOpen?() }
            .contextMenu {
                Button {
                    onOpen?()
                } label: {
                    Label("打开帖子", systemImage: "arrow.up.right.square")
                }
                Button {
                    UIPasteboard.general.string = "\(NSConfig.base)/post-\(post.id)-1"
                } label: {
                    Label("复制帖子链接", systemImage: "link")
                }
                Button {
                    UIPasteboard.general.string = "\(post.id)"
                } label: {
                    Label("复制帖子 ID", systemImage: "number")
                }
            } preview: {
                PostLongPressPreviewView(summary: post)
                    .environmentObject(settings)
                    .environmentObject(SessionStore.shared)
                    .environmentObject(LocalStore.shared)
            }
    }
}

// MARK: - 共用克制微型组件（中性灰板块标签 / 简洁状态标 / 热度阈值）

private enum FeedMetricStyle {
    static func isHot(_ comments: Int) -> Bool { comments >= 30 }
}

/// 克制板块标签：中性浅灰底 + 极小低饱和度彩点，不抢标题视觉焦点
private struct CategoryQuietChip: View {
    let text: String
    let theme: AppTheme
    var fontSize: CGFloat = 10.5
    var showDot: Bool = true

    var body: some View {
        let dot = FeedTemplate.categoryTint(for: text, accent: theme.accent, dark: theme.isDark)
        HStack(spacing: 4) {
            if showDot {
                Circle()
                    .fill(dot.opacity(theme.isDark ? 0.85 : 0.72))
                    .frame(width: 5, height: 5)
            }
            Text(text)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(Color.secondary.opacity(theme.isDark ? 0.14 : 0.08), in: Capsule())
        .fixedSize()
    }
}

private struct PostStatusPills: View {
    let post: PostSummary
    let accent: Color

    var body: some View {
        HStack(spacing: 4.5) {
            if post.pinned {
                HStack(spacing: 2) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                    Text("置顶")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(accent)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            if post.locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9.5))
                    .foregroundColor(.secondary.opacity(0.8))
            }
            if let r = post.requiredLevel, r > 0 {
                Text(r == 255 ? "私密" : "Lv.\(r)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(accent.opacity(0.9))
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1.5)
                    .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
        }
        .fixedSize()
    }
}

/// 统一列表容器包装（通栏细线 / 卡片 / 描边）
private func wrapFeedRow<Content: View>(
    theme: AppTheme,
    flushHPad: CGFloat = 16,
    cardVPad: CGFloat = 4,
    @ViewBuilder content: () -> Content
) -> some View {
    Group {
        if theme.listLayout == .flush {
            VStack(spacing: 0) {
                content()
                Divider()
                    .overlay(theme.dividerColor)
                    .padding(.leading, flushHPad)
            }
        } else {
            let shape = RoundedRectangle(cornerRadius: theme.cardCornerRadius, style: .continuous)
            content()
                .background(theme.surfaceBackground, in: shape)
                .overlay(
                    shape.stroke(theme.borderColor, lineWidth: theme.cardBorderWidth)
                        .allowsHitTesting(false)
                )
                .shadow(
                    color: theme.cardHasShadow ? Color.black.opacity(0.035) : .clear,
                    radius: theme.cardHasShadow ? 5 : 0,
                    x: 0,
                    y: theme.cardHasShadow ? 1.5 : 0
                )
                .padding(.horizontal, 14)
                .padding(.vertical, cardVPad)
        }
    }
}

// MARK: - 00. 清朗头像（1:1 对齐参考图：左 36pt 圆头像 + 标题 + 单行纯灰作者/时间/板块与右置浏览/评论数）
// 在「素净通栏」(.flush) 下呈现纯白通栏细线；在「柔卡清朗」(.card) 下呈现浅灰底圆角白卡。
private struct ClarityPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }

    private var metaText: String {
        var parts: [String] = []
        if showAuthor, !post.author.isEmpty { parts.append(post.author) }
        if !timeLabel.isEmpty { parts.append(timeLabel) }
        if !post.category.isEmpty { parts.append(post.category) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let isCard = theme.listLayout != .flush
        let rowBg: Color = theme.surfaceBackground
        let titleColor: Color = isRead
            ? .secondary
            : (theme.isDark ? Color.white.opacity(0.95) : Color(red: 0.08, green: 0.08, blue: 0.09))
        let metaColor: Color = theme.isDark
            ? Color.white.opacity(0.50)
            : Color.black.opacity(0.42)
        let metricColor: Color = theme.isDark
            ? Color.white.opacity(0.48)
            : Color.black.opacity(0.40)

        let rowContent = HStack(alignment: .top, spacing: 11 * settings.layout) {
            if showAuthor {
                AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                           size: 36 * settings.layout, name: post.author)
                    .padding(.top, 1)
            }

            VStack(alignment: .leading, spacing: 6 * settings.layout) {
                HStack(alignment: .top, spacing: 6) {
                    Text(post.title)
                        .font(settings.font(15.5 * settings.layoutFontScale,
                                            weight: isRead ? .regular : .medium))
                        .lineSpacing(3)
                        .foregroundColor(titleColor)
                        .lineLimit(titleLines)
                        .multilineTextAlignment(.leading)

                    if theme.id == .clarity, let r = post.requiredLevel, r > 0 {
                        Text(r == 255 ? "私密" : "Lv.\(r)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                theme.accent.opacity(theme.isDark ? 0.22 : 0.14),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .fixedSize()
                            .padding(.top, 2)
                    }

                    Spacer(minLength: 0)

                    if post.pinned {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 12))
                            .foregroundColor(theme.accent)
                            .padding(.top, 3)
                    }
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
                    if theme.id != .clarity, let r = post.requiredLevel, r > 0 {
                        Text(r == 255 ? "私密" : "Lv.\(r)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(theme.accent.opacity(0.9))
                    }

                    Spacer(minLength: 4)

                    if post.countsKnown != false {
                        HStack(spacing: 10) {
                            HStack(spacing: 3) {
                                Image(systemName: "eye")
                                    .font(.system(size: 11))
                                Text(formatCount(post.views))
                                    .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                            }
                            HStack(spacing: 3) {
                                Image(systemName: "bubble.left")
                                    .font(.system(size: 10.5))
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
        .padding(.vertical, isCard ? 12 * settings.layout : 12.5 * settings.layout)

        if isCard {
            let shape = RoundedRectangle(cornerRadius: theme.cardCornerRadius > 0 ? theme.cardCornerRadius : 14, style: .continuous)
            rowContent
                .background(rowBg, in: shape)
                .overlay(
                    shape.stroke(theme.borderColor, lineWidth: theme.cardBorderWidth)
                        .allowsHitTesting(false)
                )
                .shadow(
                    color: theme.id == .cleanCard && !theme.isDark
                        ? Color.black.opacity(0.025)
                        : (theme.cardHasShadow ? Color.black.opacity(0.035) : .clear),
                    radius: theme.id == .cleanCard ? 4 : (theme.cardHasShadow ? 5 : 0),
                    x: 0,
                    y: theme.id == .cleanCard ? 1 : (theme.cardHasShadow ? 1.5 : 0)
                )
                .padding(.horizontal, theme.id == .cleanCard ? 10 : 12)
                .padding(.vertical, 4)
        } else {
            VStack(spacing: 0) {
                rowContent
                    .background(rowBg)
                Divider()
                    .overlay(theme.dividerColor)
                    .padding(.horizontal, 16)
            }
        }
    }
}

// MARK: - 0. 知乎宽卡（忠实还原 zhihu-minus-minus FeedCard.tsx + designTokens.json）
// 6pt 极窄外边距（mx-1.5）、16pt 舒展内边距（p-4）、12pt 圆角、8pt 卡片间距；
// 浅色 #FFFFFF 落 #F6F6F6、深色 #1E1E22 落 #121212；零边框、零阴影，靠色阶拉开层次。
private struct ZhihuPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        let useZhihuBase = (theme.id == .liquid && !settings.hasCustomPageBackground)
        let cardSurface: Color = useZhihuBase
            ? (theme.isDark ? Color(red: 0.118, green: 0.118, blue: 0.133) : Color.white)
            : theme.surfaceBackground
        let titleColor: Color = isRead
            ? .secondary
            : (theme.isDark ? Color.white : Color(red: 0.102, green: 0.102, blue: 0.102))
        let secondaryColor: Color = theme.isDark
            ? Color(red: 0.733, green: 0.733, blue: 0.733)
            : Color(red: 0.40, green: 0.40, blue: 0.40)
        let tertiaryColor: Color = theme.isDark
            ? Color(red: 0.62, green: 0.62, blue: 0.62)
            : Color(red: 0.60, green: 0.60, blue: 0.60)
        let tagBg: Color = theme.isDark
            ? Color.white.opacity(0.08)
            : Color(red: 0, green: 0, blue: 0.518).opacity(0.05)

        VStack(alignment: .leading, spacing: 8 * settings.layout) {
            // 第一行：22pt 头像 + 13pt 作者 + 时间（左） / 极简方形板块标签（右）
            HStack(spacing: 8) {
                if showAuthor, !post.author.isEmpty {
                    AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                               size: 22 * settings.layout, name: post.author)
                    Text(post.author)
                        .font(settings.font(13 * settings.layoutFontScale))
                        .foregroundColor(secondaryColor)
                        .lineLimit(1)
                }
                if !timeLabel.isEmpty {
                    Text(showAuthor && !post.author.isEmpty ? "· \(timeLabel)" : timeLabel)
                        .font(settings.font(12 * settings.layoutFontScale))
                        .foregroundColor(tertiaryColor)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if !post.category.isEmpty {
                    Text(post.category)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundColor(tertiaryColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(tagBg, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .fixedSize()
                }
            }

            // 第二行：宽幅舒展标题（16.5pt semibold，高对比阅读主焦点）
            Text(post.title)
                .font(settings.font(16.5 * settings.layoutFontScale,
                                    weight: isRead ? .regular : .semibold))
                .lineSpacing(4)
                .foregroundColor(titleColor)
                .lineLimit(titleLines)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            // 第三行：平实底部信息栏（浏览量 + 评论数 + 必要状态标，无多余胶囊底色）
            if post.countsKnown != false || post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                HStack(spacing: 16) {
                    if post.countsKnown != false {
                        HStack(spacing: 4) {
                            Image(systemName: "eye")
                                .font(.system(size: 12))
                            Text("\(formatCount(post.views)) 浏览")
                                .font(settings.font(12.5 * settings.layoutFontScale).monospacedDigit())
                        }
                        .foregroundColor(secondaryColor)

                        HStack(spacing: 4) {
                            Image(systemName: "bubble.right")
                                .font(.system(size: 12))
                            Text("\(formatCount(post.comments)) 评论")
                                .font(settings.font(12.5 * settings.layoutFontScale,
                                                    weight: hot ? .semibold : .regular).monospacedDigit())
                        }
                        .foregroundColor(hot ? theme.accent : secondaryColor)
                    }
                    Spacer(minLength: 4)
                    if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                        PostStatusPills(post: post, accent: theme.accent)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 15 * settings.layout)
        .padding(.bottom, 12 * settings.layout)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
    }
}

// MARK: - 1. 舒雅留白（去胶囊、去杂色、极度舒适耐读）
private struct CalmPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        wrapFeedRow(theme: theme, flushHPad: 18, cardVPad: 4) {
            VStack(alignment: .leading, spacing: 8 * settings.layout) {
                // 第一行：克制的单色元信息（小头像 + 作者 · 时间 · 板块）
                HStack(spacing: 6) {
                    if showAuthor, !post.author.isEmpty {
                        AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                                   size: 18 * settings.layout, name: post.author)
                        Text(post.author)
                            .font(settings.font(12 * settings.layoutFontScale, weight: .medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    if !timeLabel.isEmpty {
                        Text("· \(timeLabel)")
                            .font(settings.font(12 * settings.layoutFontScale))
                            .foregroundColor(.secondary.opacity(0.78))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if !post.category.isEmpty {
                        Text(post.category)
                            .font(settings.font(11.5 * settings.layoutFontScale, weight: .medium))
                            .foregroundColor(.secondary.opacity(0.85))
                            .lineLimit(1)
                    }
                }

                // 第二行：清晰舒展的标题（单一视觉焦点）
                Text(post.title)
                    .font(settings.font(16 * settings.layoutFontScale,
                                        weight: isRead ? .regular : .medium))
                    .lineSpacing(4)
                    .foregroundColor(isRead ? .secondary : .primary)
                    .lineLimit(titleLines)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                // 第三行：安静的纯灰浏览/评论数据 + 必要的状态小标
                if post.countsKnown != false || post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                    HStack(spacing: 12) {
                        if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                            PostStatusPills(post: post, accent: theme.accent)
                        }
                        if post.countsKnown != false {
                            HStack(spacing: 3.5) {
                                Image(systemName: "eye")
                                    .font(.system(size: 10.5))
                                Text(formatCount(post.views))
                                    .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                            }
                            .foregroundColor(.secondary.opacity(0.72))

                            HStack(spacing: 3.5) {
                                Image(systemName: "bubble.right")
                                    .font(.system(size: 10.5))
                                Text(verbatim: formatCount(post.comments))
                                    .font(settings.font(11.5 * settings.layoutFontScale,
                                                        weight: hot ? .semibold : .regular).monospacedDigit())
                            }
                            .foregroundColor(hot ? theme.accent : .secondary.opacity(0.78))
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, theme.listLayout == .flush ? 18 : 15)
            .padding(.vertical, (theme.listLayout == .flush ? 14 : 13) * settings.layout)
        }
    }
}

// MARK: - 2. 右置数据（左文右数，无多余底框，极高扫读效率）
private struct SplitMetaPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        wrapFeedRow(theme: theme, flushHPad: 18, cardVPad: 3.5) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 7 * settings.layout) {
                    Text(post.title)
                        .font(settings.font(15.5 * settings.layoutFontScale,
                                            weight: isRead ? .regular : .medium))
                        .lineSpacing(3.2)
                        .foregroundColor(isRead ? .secondary : .primary)
                        .lineLimit(titleLines)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 5.5) {
                        if showAuthor, !post.author.isEmpty {
                            AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                                       size: 16 * settings.layout, name: post.author)
                            Text(post.author)
                                .font(settings.font(11.5 * settings.layoutFontScale))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        if !timeLabel.isEmpty {
                            Text("· \(timeLabel)")
                                .font(settings.font(11.5 * settings.layoutFontScale))
                                .foregroundColor(.secondary.opacity(0.75))
                                .lineLimit(1)
                        }
                        if !post.category.isEmpty {
                            Text("· \(post.category)")
                                .font(settings.font(11.5 * settings.layoutFontScale))
                                .foregroundColor(.secondary.opacity(0.85))
                                .lineLimit(1)
                        }
                        if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                            PostStatusPills(post: post, accent: theme.accent)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if post.countsKnown != false {
                    VStack(alignment: .trailing, spacing: 3) {
                        HStack(spacing: 2.5) {
                            Image(systemName: "bubble.right")
                                .font(.system(size: 9.5))
                                .foregroundColor(hot ? theme.accent : .secondary.opacity(0.65))
                            Text(verbatim: formatCount(post.comments))
                                .font(settings.font(13.5 * settings.layoutFontScale,
                                                    weight: hot ? .semibold : .medium).monospacedDigit())
                                .foregroundColor(hot ? theme.accent : .primary.opacity(isRead ? 0.45 : 0.78))
                        }
                        HStack(spacing: 2.5) {
                            Image(systemName: "eye")
                                .font(.system(size: 9))
                            Text(formatCount(post.views))
                                .font(.system(size: 10.5).monospacedDigit())
                        }
                        .foregroundColor(.secondary.opacity(0.68))
                    }
                    .frame(minWidth: 44, alignment: .trailing)
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, theme.listLayout == .flush ? 18 : 14)
            .padding(.vertical, 12.5 * settings.layout)
        }
    }
}

// MARK: - 3. 柔光卡片（低对比细框轻卡片，温润呼吸感）
private struct SoftCardPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let cardSurface = theme.id == .liquid && !theme.isDark && !settings.hasCustomPageBackground
            ? Color.white
            : theme.surfaceBackground
        VStack(alignment: .leading, spacing: 9 * settings.layout) {
            HStack(spacing: 8) {
                if showAuthor, !post.author.isEmpty {
                    AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                               size: 24 * settings.layout, name: post.author)
                    Text(post.author)
                        .font(settings.font(12.5 * settings.layoutFontScale, weight: .medium))
                        .foregroundColor(.primary.opacity(isRead ? 0.55 : 0.82))
                        .lineLimit(1)
                }
                if !timeLabel.isEmpty {
                    Text(timeLabel)
                        .font(settings.font(11.5 * settings.layoutFontScale))
                        .foregroundColor(.secondary.opacity(0.78))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if !post.category.isEmpty {
                    CategoryQuietChip(text: post.category, theme: theme, fontSize: 10.5, showDot: false)
                }
            }

            Text(post.title)
                .font(settings.font(15.5 * settings.layoutFontScale,
                                    weight: isRead ? .regular : .medium))
                .lineSpacing(3.5)
                .foregroundColor(isRead ? .secondary : .primary)
                .lineLimit(titleLines)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            if post.countsKnown != false || post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                HStack(spacing: 10) {
                    if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                        PostStatusPills(post: post, accent: theme.accent)
                    }
                    Spacer(minLength: 0)
                    if post.countsKnown != false {
                        HStack(spacing: 3) {
                            Image(systemName: "eye").font(.system(size: 10.5))
                            Text(formatCount(post.views))
                                .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                        }
                        .foregroundColor(.secondary.opacity(0.72))

                        HStack(spacing: 3) {
                            Image(systemName: "bubble.right").font(.system(size: 10.5))
                            Text(verbatim: formatCount(post.comments))
                                .font(settings.font(11.5 * settings.layoutFontScale,
                                                    weight: hot ? .semibold : .regular).monospacedDigit())
                        }
                        .foregroundColor(hot ? theme.accent : .secondary.opacity(0.78))
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13 * settings.layout)
        .background(cardSurface, in: shape)
        .overlay(
            shape.stroke(theme.borderColor.opacity(theme.isDark ? 0.9 : 0.75), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 4.5)
    }
}

// MARK: - 4. 杂志精排（去噪升级版：中性轻量板块标签 + 克制回复胶囊）
private struct EditorialPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        wrapFeedRow(theme: theme, flushHPad: 16, cardVPad: 4) {
            VStack(alignment: .leading, spacing: 8 * settings.layout) {
                HStack(spacing: 7) {
                    if showAuthor, !post.author.isEmpty {
                        AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                                   size: 20 * settings.layout, name: post.author)
                        Text(post.author)
                            .font(settings.font(12.5 * settings.layoutFontScale, weight: .medium))
                            .foregroundColor(.primary.opacity(isRead ? 0.52 : 0.80))
                            .lineLimit(1)
                    }
                    if !timeLabel.isEmpty {
                        if showAuthor && !post.author.isEmpty {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary.opacity(0.55))
                        }
                        Text(timeLabel)
                            .font(settings.font(12 * settings.layoutFontScale))
                            .foregroundColor(.secondary.opacity(0.85))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if !post.category.isEmpty {
                        CategoryQuietChip(text: post.category, theme: theme, fontSize: 10.5)
                    }
                }

                Text(post.title)
                    .font(settings.font(16 * settings.layoutFontScale,
                                        weight: isRead ? .regular : .medium))
                    .lineSpacing(3.5)
                    .foregroundColor(isRead ? .secondary : .primary)
                    .lineLimit(titleLines)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if post.countsKnown != false || post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                    HStack(spacing: 8) {
                        if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                            PostStatusPills(post: post, accent: theme.accent)
                        }
                        if post.countsKnown != false {
                            HStack(spacing: 3.5) {
                                Image(systemName: "eye").font(.system(size: 10.5))
                                Text(formatCount(post.views))
                                    .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                            }
                            .foregroundColor(.secondary.opacity(0.76))
                        }
                        Spacer(minLength: 6)
                        if post.countsKnown != false {
                            HStack(spacing: 3.5) {
                                Image(systemName: "bubble.right").font(.system(size: 10))
                                Text(verbatim: formatCount(post.comments))
                                    .font(settings.font(11.5 * settings.layoutFontScale,
                                                        weight: hot ? .semibold : .medium).monospacedDigit())
                            }
                            .foregroundColor(hot ? theme.accent : .secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                hot ? theme.accent.opacity(theme.isDark ? 0.16 : 0.09)
                                    : Color.secondary.opacity(theme.isDark ? 0.12 : 0.065),
                                in: Capsule()
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, theme.listLayout == .flush ? 16 : 14)
            .padding(.vertical, 13 * settings.layout)
        }
    }
}

// MARK: - 5. 精致卡片（去噪升级版：圆角独立卡片 + 头部头像行 + 中性标签）
private struct ModernCardPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: max(theme.cardCornerRadius, 15), style: .continuous)
        let cardSurface = theme.id == .liquid && !theme.isDark && !settings.hasCustomPageBackground
            ? Color.white
            : theme.surfaceBackground
        VStack(alignment: .leading, spacing: 10 * settings.layout) {
            HStack(spacing: 9) {
                if showAuthor, !post.author.isEmpty {
                    AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                               size: 30 * settings.layout, name: post.author)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(post.author)
                                .font(settings.font(13 * settings.layoutFontScale, weight: .medium))
                                .foregroundColor(.primary.opacity(isRead ? 0.55 : 0.90))
                                .lineLimit(1)
                            if let lv = post.level {
                                Text(verbatim: "Lv.\(lv)")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundColor(.secondary.opacity(0.8))
                            }
                        }
                        if !timeLabel.isEmpty {
                            Text(timeLabel)
                                .font(settings.font(11 * settings.layoutFontScale))
                                .foregroundColor(.secondary.opacity(0.75))
                                .lineLimit(1)
                        }
                    }
                } else if !timeLabel.isEmpty {
                    Text(timeLabel)
                        .font(settings.font(11 * settings.layoutFontScale))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 6)
                if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                    PostStatusPills(post: post, accent: theme.accent)
                }
            }

            Text(post.title)
                .font(settings.font(16 * settings.layoutFontScale,
                                    weight: isRead ? .regular : .medium))
                .lineSpacing(3.2)
                .foregroundColor(isRead ? .secondary : .primary)
                .lineLimit(titleLines)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if !post.category.isEmpty {
                    CategoryQuietChip(text: post.category, theme: theme, fontSize: 10.5)
                }
                Spacer(minLength: 6)
                if post.countsKnown != false {
                    HStack(spacing: 12) {
                        HStack(spacing: 3) {
                            Image(systemName: "eye").font(.system(size: 10.5))
                            Text(formatCount(post.views))
                                .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                        }
                        .foregroundColor(.secondary.opacity(0.76))
                        HStack(spacing: 3) {
                            Image(systemName: "bubble.right").font(.system(size: 10.5))
                            Text(verbatim: formatCount(post.comments))
                                .font(settings.font(11.5 * settings.layoutFontScale,
                                                    weight: hot ? .semibold : .regular).monospacedDigit())
                        }
                        .foregroundColor(hot ? theme.accent : .secondary.opacity(0.82))
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13 * settings.layout)
        .background(cardSurface, in: shape)
        .overlay(
            shape.stroke(theme.borderColor.opacity(theme.isDark ? 0.9 : 0.7), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .shadow(
            color: theme.isDark || theme.id == .minimal ? .clear : Color.black.opacity(0.035),
            radius: theme.isDark || theme.id == .minimal ? 0 : 6,
            x: 0,
            y: theme.isDark || theme.id == .minimal ? 0 : 1.5
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 4.5)
    }
}

// MARK: - 6. 论坛榜单（去噪升级版：高密扫读 + 柔和回复数方标）
private struct CompactBoardPostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        wrapFeedRow(theme: theme, flushHPad: 16, cardVPad: 3.5) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 6 * settings.layout) {
                    Text(post.title)
                        .font(settings.font(15.5 * settings.layoutFontScale,
                                            weight: isRead ? .regular : .medium))
                        .lineSpacing(2.5)
                        .foregroundColor(isRead ? .secondary : .primary)
                        .lineLimit(titleLines)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 5.5) {
                        if showAuthor, !post.author.isEmpty {
                            AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                                       size: 15 * settings.layout, name: post.author)
                            Text(post.author)
                                .font(settings.font(11.5 * settings.layoutFontScale))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        if !timeLabel.isEmpty {
                            Text(timeLabel)
                                .font(settings.font(11.5 * settings.layoutFontScale))
                                .foregroundColor(.secondary.opacity(0.75))
                                .lineLimit(1)
                        }
                        if !post.category.isEmpty {
                            Text("· \(post.category)")
                                .font(settings.font(11.5 * settings.layoutFontScale))
                                .foregroundColor(.secondary.opacity(0.85))
                                .lineLimit(1)
                        }
                        if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                            PostStatusPills(post: post, accent: theme.accent)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if post.countsKnown != false {
                    VStack(spacing: 1) {
                        Text(verbatim: formatCount(post.comments))
                            .font(settings.font(13.5 * settings.layoutFontScale, weight: .semibold).monospacedDigit())
                            .foregroundColor(hot ? theme.accent : .primary.opacity(isRead ? 0.45 : 0.78))
                        Text(formatCount(post.views))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundColor(.secondary.opacity(0.72))
                    }
                    .frame(minWidth: 44)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 6)
                    .background(
                        hot ? theme.accent.opacity(theme.isDark ? 0.15 : 0.09)
                            : Color.secondary.opacity(theme.isDark ? 0.10 : 0.055),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                }
            }
            .padding(.horizontal, theme.listLayout == .flush ? 16 : 13)
            .padding(.vertical, 11 * settings.layout)
        }
    }
}

// MARK: - 7. 轻盈杂志（大字标题 + 细彩点索引 + 精致小头像，保留全部要素）
private struct TimelinePostRow: View {
    let post: PostSummary
    let isRead: Bool
    let titleLines: Int
    let showAuthor: Bool
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private var timeLabel: String { post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText) }
    private var hot: Bool { FeedMetricStyle.isHot(post.comments) }

    var body: some View {
        let dotColor = FeedTemplate.categoryTint(for: post.category, accent: theme.accent, dark: theme.isDark)
        wrapFeedRow(theme: theme, flushHPad: 18, cardVPad: 4) {
            VStack(alignment: .leading, spacing: 7 * settings.layout) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(dotColor.opacity(theme.isDark ? 0.85 : 0.75))
                        .frame(width: 5.5, height: 5.5)
                    if !post.category.isEmpty {
                        Text(post.category)
                            .font(settings.font(11.5 * settings.layoutFontScale, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    if !timeLabel.isEmpty {
                        Text("· \(timeLabel)")
                            .font(settings.font(11.5 * settings.layoutFontScale))
                            .foregroundColor(.secondary.opacity(0.75))
                    }
                    Spacer(minLength: 6)
                    if showAuthor, !post.author.isEmpty {
                        Text(post.author)
                            .font(settings.font(11.5 * settings.layoutFontScale))
                            .foregroundColor(.secondary.opacity(0.88))
                            .lineLimit(1)
                        AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                                   size: 16 * settings.layout, name: post.author)
                    }
                }

                Text(post.title)
                    .font(settings.font(16.5 * settings.layoutFontScale,
                                        weight: isRead ? .regular : .semibold))
                    .lineSpacing(4)
                    .foregroundColor(isRead ? .secondary : .primary)
                    .lineLimit(titleLines)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    if post.pinned || post.locked || (post.requiredLevel ?? 0) > 0 {
                        PostStatusPills(post: post, accent: theme.accent)
                    }
                    if post.countsKnown != false {
                        Text("\(formatCount(post.views)) 阅读")
                            .font(settings.font(11.5 * settings.layoutFontScale).monospacedDigit())
                            .foregroundColor(.secondary.opacity(0.74))
                        Text("·")
                            .foregroundColor(.secondary.opacity(0.45))
                        Text("\(formatCount(post.comments)) 评论")
                            .font(settings.font(11.5 * settings.layoutFontScale,
                                                weight: hot ? .semibold : .regular).monospacedDigit())
                            .foregroundColor(hot ? theme.accent : .secondary.opacity(0.8))
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, theme.listLayout == .flush ? 18 : 15)
            .padding(.vertical, 14 * settings.layout)
        }
    }
}

// MARK: - 设置页实时预览用缩略行
struct FeedTemplatePreviewSample: View {
    let template: FeedTemplate
    let theme: AppTheme
    @EnvironmentObject private var settings: AppSettings

    private let title1 = "分享一套自建监控面板的轻量方案"
    private let title2 = "大家最近续费小鸡都选哪家的线路？"

    var body: some View {
        let isCard = (template == .zhihu || template == .modernCard || template == .softCard || theme.listLayout != .flush)
        VStack(spacing: isCard ? 6 : 0) {
            sampleRow(title: title1, author: "alice", time: "2m", cat: "技术", views: "1.2k", replies: 42, hot: true, showDivider: true)
            sampleRow(title: title2, author: "bob", time: "8m", cat: "日常", views: "640", replies: 11, hot: false, showDivider: false)
        }
    }

    @ViewBuilder
    private func sampleRow(title: String, author: String, time: String, cat: String,
                           views: String, replies: Int, hot: Bool, showDivider: Bool) -> some View {
        let tint = FeedTemplate.categoryTint(for: cat, accent: theme.accent, dark: theme.isDark)
        let isCard = (template == .zhihu || template == .modernCard || template == .softCard || theme.listLayout != .flush)
        let shape = RoundedRectangle(cornerRadius: min(max(theme.cardCornerRadius, 10), 12), style: .continuous)

        let inner: AnyView = {
            switch template {
            case .clarity:
                return AnyView(
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(theme.accent.opacity(0.24)).frame(width: 24, height: 24)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3.5) {
                            Text(title).font(settings.font(11.5, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                            HStack(spacing: 4) {
                                Text("\(author) · \(time) · \(cat)")
                                    .font(settings.font(8.5)).foregroundColor(.secondary).lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(views)  \(replies)")
                                    .font(settings.font(8.5).monospacedDigit()).foregroundColor(.secondary)
                            }
                        }
                    }
                )
            case .zhihu:
                return AnyView(
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Circle().fill(theme.accent.opacity(0.24)).frame(width: 14, height: 14)
                            Text("\(author) · \(time)").font(settings.font(9)).foregroundColor(.secondary)
                            Spacer()
                            Text(cat).font(.system(size: 8)).foregroundColor(.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1.5)
                                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
                        }
                        Text(title).font(settings.font(11.5, weight: .semibold)).foregroundColor(.primary).lineLimit(1)
                        Text("\(views) 浏览   \(replies) 评论").font(.system(size: 8.5).monospacedDigit())
                            .foregroundColor(hot ? theme.accent : .secondary)
                    }
                )
            case .calm:
                return AnyView(
                    VStack(alignment: .leading, spacing: 3.5) {
                        HStack(spacing: 4) {
                            Circle().fill(theme.accent.opacity(0.24)).frame(width: 12, height: 12)
                            Text("\(author) · \(time)").font(settings.font(9)).foregroundColor(.secondary)
                            Spacer()
                            Text(cat).font(settings.font(9)).foregroundColor(.secondary)
                        }
                        Text(title).font(settings.font(11.5, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                        Text("\(views)   ·   \(replies)").font(.system(size: 8.5).monospacedDigit())
                            .foregroundColor(hot ? theme.accent : .secondary)
                    }
                )
            case .splitMeta:
                return AnyView(
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title).font(settings.font(11, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                            HStack(spacing: 3) {
                                Circle().fill(theme.accent.opacity(0.24)).frame(width: 11, height: 11)
                                Text("\(author) · \(time) · \(cat)").font(settings.font(8.5)).foregroundColor(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("\(replies)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundColor(hot ? theme.accent : .primary)
                            Text(views).font(.system(size: 8).monospacedDigit()).foregroundColor(.secondary)
                        }
                    }
                )
            case .softCard:
                return AnyView(
                    VStack(alignment: .leading, spacing: 3.5) {
                        HStack(spacing: 4) {
                            Circle().fill(theme.accent.opacity(0.24)).frame(width: 15, height: 15)
                            Text("\(author)  \(time)").font(settings.font(9)).foregroundColor(.secondary)
                            Spacer()
                            Text(cat).font(.system(size: 8, weight: .medium)).foregroundColor(.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1.5)
                                .background(Color.secondary.opacity(0.10), in: Capsule())
                        }
                        Text(title).font(settings.font(11.5, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                        HStack {
                            Spacer()
                            Text("\(views) · \(replies)").font(.system(size: 8.5).monospacedDigit())
                                .foregroundColor(hot ? theme.accent : .secondary)
                        }
                    }
                )
            case .editorial:
                return AnyView(
                    VStack(alignment: .leading, spacing: 3.5) {
                        HStack(spacing: 4) {
                            Circle().fill(theme.accent.opacity(0.24)).frame(width: 13, height: 13)
                            Text("\(author) · \(time)").font(settings.font(9)).foregroundColor(.secondary)
                            Spacer()
                            HStack(spacing: 2.5) {
                                Circle().fill(tint).frame(width: 4, height: 4)
                                Text(cat).font(.system(size: 8)).foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 4.5).padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.09), in: Capsule())
                        }
                        Text(title).font(settings.font(11.5, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                        HStack {
                            Text(views).font(.system(size: 8.5).monospacedDigit()).foregroundColor(.secondary)
                            Spacer()
                            Text("\(replies)").font(.system(size: 8.5, weight: .semibold).monospacedDigit())
                                .foregroundColor(hot ? theme.accent : .secondary)
                                .padding(.horizontal, 5.5).padding(.vertical, 1)
                                .background((hot ? theme.accent : Color.secondary).opacity(0.11), in: Capsule())
                        }
                    }
                )
            case .modernCard:
                return AnyView(
                    VStack(alignment: .leading, spacing: 3.5) {
                        HStack(spacing: 5) {
                            Circle().fill(theme.accent.opacity(0.24)).frame(width: 17, height: 17)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(author).font(settings.font(9, weight: .medium)).foregroundColor(.primary)
                                Text(time).font(settings.font(8)).foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        Text(title).font(settings.font(11.5, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                        HStack {
                            HStack(spacing: 2.5) {
                                Circle().fill(tint).frame(width: 4, height: 4)
                                Text(cat).font(.system(size: 8)).foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 4.5).padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.09), in: Capsule())
                            Spacer()
                            Text("\(views) · \(replies)").font(.system(size: 8.5).monospacedDigit())
                                .foregroundColor(hot ? theme.accent : .secondary)
                        }
                    }
                )
            case .compactBoard:
                return AnyView(
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2.5) {
                            Text(title).font(settings.font(11, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                            HStack(spacing: 3) {
                                Circle().fill(theme.accent.opacity(0.24)).frame(width: 11, height: 11)
                                Text("\(author) · \(time) · \(cat)").font(settings.font(8.5)).foregroundColor(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        VStack(spacing: 0) {
                            Text("\(replies)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundColor(hot ? theme.accent : .primary)
                            Text(views).font(.system(size: 7.5).monospacedDigit()).foregroundColor(.secondary)
                        }
                        .frame(width: 30)
                        .padding(.vertical, 3)
                        .background((hot ? theme.accent : Color.secondary).opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                )
            case .timeline:
                return AnyView(
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Circle().fill(tint).frame(width: 4.5, height: 4.5)
                            Text("\(cat) · \(time)").font(settings.font(8.5)).foregroundColor(.secondary)
                            Spacer()
                            Text(author).font(settings.font(8.5)).foregroundColor(.secondary)
                            Circle().fill(theme.accent.opacity(0.24)).frame(width: 11, height: 11)
                        }
                        Text(title).font(settings.font(11.5, weight: .semibold)).foregroundColor(.primary).lineLimit(1)
                        Text("\(views) 阅读 · \(replies) 评论").font(settings.font(8.5).monospacedDigit()).foregroundColor(.secondary)
                    }
                )
            case .classic:
                return AnyView(
                    HStack(spacing: 8) {
                        Circle().fill(theme.accent.opacity(0.24)).frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).font(settings.font(11.5, weight: .medium)).foregroundColor(.primary).lineLimit(1)
                            Text("\(author) · \(time) · \(cat)   \(views) / \(replies)")
                                .font(settings.font(8.5)).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                )
            }
        }()

        if isCard {
            inner
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(theme.surfaceBackground, in: shape)
                .overlay(shape.stroke(theme.borderColor.opacity(0.8), lineWidth: 0.6))
        } else {
            VStack(spacing: 0) {
                inner
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(theme.surfaceBackground)
                if showDivider {
                    Divider().overlay(theme.dividerColor).padding(.leading, 10)
                }
            }
        }
    }
}
