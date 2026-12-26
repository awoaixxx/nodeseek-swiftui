import SwiftUI
import UIKit
import SafariServices
import Photos
import WebKit

// MARK: - Liquid glass background (iOS 26 UIGlassEffect, fallback frosted)
//
// Material parameters follow huamurui/zhihu-minus-minus:
// - iOS 26+: system Liquid Glass, style "regular", no tint, no shadow
//   (src/components/home/GlassTopNavigation.tsx GlassView
//   glassEffectStyle="regular"; src/components/surfaces/
//   FloatingSurface.tsx glassStyle default 'regular'; the native bottom
//   bar in src/app/(tabs)/_layout.ios.tsx is the system tab bar with
//   minimizeBehavior onScrollDown and shadowColor = contentBorder).
// - Border: hairline in the theme border colour (GlassTopNavigation /
//   custom bottom bar: borderWidth StyleSheet.hairlineWidth,
//   borderColor contentBorder), drawn as a capsule stroke below.
// - Shape: borderRadius = half the height (top track 24/48, custom
//   bottom bar 32/64) with overflow 'hidden' on the wrapper
//   (tabsTrackWrapper / bottomBlur). Here: clipShape capsule, so the
//   glass, its corners and the content are all masked to the capsule.
// - Fallback (no Liquid Glass): BlurView over a tinted ground,
//   intensity 130 for the bottom bar / 100 for the top track, tint
//   light/dark, backgroundColor rgba(255,255,255,0.85) in light mode
//   and rgba(0,0,0,0.7) in dark mode (src/app/(tabs)/index.tsx custom
//   bottom bar; GlassTopNavigation fallback). Mapped to
//   systemUltraThinMaterial + the same tint colours on contentView.
//
// Grey square backing (1.0.5 screenshot) root cause: glassCapsule put a
// SwiftUI .shadow (black 0.12, radius 14) on the rectangular frame and
// the tab bar then applied .clipped(), which clipped that shadow to
// the frame rectangle — a grey plate exactly the size of the bar,
// visible at the capsule's corners. The glass view itself was already
// corner-clipped. Fix, matching the reference (which has no shadow at
// all): drop the shadow, drop the rectangular clip, mask everything
// to the capsule shape, and move the border off the UIKit layer (it
// was white 0.45 in makeUIView but label 0.12 in updateUIView) onto a
// single hairline capsule stroke.
struct GlassBackground: UIViewRepresentable {
    var cornerRadius: CGFloat = 28
    func makeUIView(context: Context) -> UIVisualEffectView {
        let v: UIVisualEffectView
        if #available(iOS 26.0, *),
           let glassClass = NSClassFromString("UIGlassEffect") as? UIVisualEffect.Type {
            // Runtime lookup: UIGlassEffect exists on iOS 26+ devices even when
            // built with an older SDK that doesn't declare it.
            // 1.1.4: clear style (1.1.3) on a white page is
            // indistinguishable from solid white — device screenshot
            // still read as white bars. Use the regular style (system
            // tab-bar glass: frosted, content blurred through) with
            // NO tint and NO white overlay layer; the white sheen
            // gradient that caused the 1.1.2 white bar stays removed.
            let effect = glassClass.init()
            if effect.responds(to: Selector(("setStyle:"))) {
                effect.setValue(0, forKey: "style")
            }
            if effect.responds(to: Selector(("setTintColor:"))) {
                effect.setValue(nil, forKey: "tintColor")
            }
            v = UIVisualEffectView(effect: effect)
            v.contentView.backgroundColor = .clear
        } else {
            // Fallback: thin-material blur only, no white ground tint.
            v = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
            v.contentView.backgroundColor = .clear
        }
        v.backgroundColor = .clear
        v.layer.cornerRadius = cornerRadius
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.layer.masksToBounds = true
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: UIVisualEffectView, context: Context) {
        v.layer.cornerRadius = cornerRadius
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.layer.masksToBounds = true
    }
}

/// Liquid-glass capsule modifier (顶栏分类胶囊/底栏五 tab 胶囊/
/// 缩小小胶囊共用）：iOS 26+ 系统 UIGlassEffect（GlassBackground
/// 运行时取类），低版本 ultraThinMaterial 模糊回退；叠一层顶部
/// 高光渐变和渐变描边（上亮下暗的镜面边），柔和阴影在裁剪之后
/// 加、形状跟随胶囊 alpha，不会出现矩形灰衬底。无实底，
/// 滚动时栏下内容透过玻璃可见。
struct GlassCapsuleModifier: ViewModifier {
    var radius: CGFloat = 28
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var settings: AppSettings
    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let theme = settings.resolvedTheme(dark: dark)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if theme.isFlatChrome {
            content
                .background(
                    shape.fill(theme.surfaceBackground.opacity(0.94))
                )
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        theme.borderColor,
                        lineWidth: max(theme.cardBorderWidth, 0.8)
                    )
                    .allowsHitTesting(false)
                )
                .shadow(
                    color: theme.id == .minimal ? .clear : Color.black.opacity(dark ? 0.25 : 0.08),
                    radius: theme.id == .minimal ? 0 : 6,
                    x: 0,
                    y: theme.id == .minimal ? 0 : 2
                )
        } else {
            // 1.1.3: no white sheen fill over the glass — that gradient (0.28
            // white at the top) over regular glass on a white page is what made
            // the top/bottom bars look solid white instead of liquid
            // transparent. Capsule = clear glass + hairline highlight border +
            // soft shadow only; content underneath stays visible.
            content
                .background(GlassBackground(cornerRadius: radius))
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: theme.id == .terminal
                                ? [theme.borderColor, Color.white.opacity(dark ? 0.20 : 0.45), theme.borderColor]
                                : [Color.white.opacity(dark ? 0.45 : 0.75),
                                   Color.primary.opacity(0.10),
                                   Color.white.opacity(dark ? 0.12 : 0.30)],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: theme.id == .terminal ? 1.0 : 0.8)
                        .allowsHitTesting(false))
                .shadow(color: Color.black.opacity(dark ? 0.35 : 0.14),
                        radius: 14, x: 0, y: 5)
        }
    }
}

extension View {
    func glassCapsule(radius: CGFloat = 28) -> some View {
        modifier(GlassCapsuleModifier(radius: radius))
    }
}

// MARK: - Avatar (UID url + page src fallback, cached/downsampled via ImageLoader)
struct AvatarView: View {
    var uid: Int?; var pageURL: String?; var size: CGFloat = 44; var name: String = ""
    @State private var image: UIImage?
    @State private var loadedKey = ""
    @State private var retryTick = 0
    @State private var loadFailed = false
    private var identity: String { "\(uid ?? 0)|\(pageURL ?? "")" }

    init(uid: Int?, pageURL: String?, size: CGFloat = 44, name: String = "") {
        self.uid = uid
        self.pageURL = pageURL
        self.size = size
        self.name = name
        // 首帧同步命中内存缓存：滚动复用/复现直接出图，
        // 不闪默认人像（1.5 头像提速文档）。
        let key = "\(uid ?? 0)|\(pageURL ?? "")"
        if let cached = ImageLoader.shared.cachedAvatarSync(uid: uid, pageURL: pageURL) {
            _image = State(initialValue: cached)
            _loadedKey = State(initialValue: key)
        } else {
            _image = State(initialValue: nil)
            _loadedKey = State(initialValue: "")
        }
    }

    private var defaultColor: Color {
        let palette: [Color] = [.orange, .blue, .green, .purple, .pink, .teal, .indigo, .brown]
        let seed = uid ?? name.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return palette[abs(seed) % palette.count]
    }
    var body: some View {
        // 复用时 State 可能还是旧身份，同步缓存优先兜底首帧。
        let resolvedImage = (loadedKey == identity ? image : nil)
            ?? ImageLoader.shared.cachedAvatarSync(uid: uid, pageURL: pageURL)
        Group {
            if let resolvedImage {
                Image(uiImage: resolvedImage).resizable().scaledToFill()
            } else {
                // Locally generated default avatar (deterministic colour
                // from uid/name + silhouette) while loading / on failure —
                // never a blank circle.
                ZStack {
                    Circle().fill(LinearGradient(
                        colors: [defaultColor, defaultColor.opacity(0.65)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.52))
                        .foregroundColor(.white.opacity(0.92))
                        .offset(y: size * 0.06)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: "\(identity)#\(retryTick)") {
            let key = identity
            if let cached = ImageLoader.shared.cachedAvatarSync(uid: uid, pageURL: pageURL) {
                image = cached; loadedKey = key; loadFailed = false
                return
            }
            if loadedKey != key { image = nil; loadFailed = false }
            if let img = await ImageLoader.shared.avatar(uid: uid, pageURL: pageURL,
                                                         maxPixel: size * 3) {
                guard !Task.isCancelled else { return }
                image = img; loadedKey = key; loadFailed = false
            } else if !Task.isCancelled {
                loadFailed = true
            }
        }
        .onAppear {
            // 只在上次确实失败时重现重试；首次出现/加载中不取消
            // 在途请求重发。失败不缓存，重试可能成功。
            if loadFailed { loadFailed = false; retryTick += 1 }
        }
    }
}

/// 帖子列表统一导航目标：列表根视图只注册这一个
/// navigationDestination(item:)，点行进详情、点头像/用户名
/// 进主页都走它（照 NS Connect 单一 push 路线）。
/// 旧版每行头像/用户名各自注册 isPresented 目的地、再叠
/// 根部 PostSummary item 目的地，同栈几十份注册真机推送
/// 不可靠，且内层 Button 嵌在整行外层 Button 里被吞，
/// 列表点头像/名字不进主页（1.1.13 真机报告）。
enum PostListTarget: Identifiable, Hashable {
    case post(PostSummary)
    case user(uid: Int, name: String)
    var id: String {
        switch self {
        case .post(let p): return "p-\(p.listID)"
        case .user(let uid, let name): return "u-\(uid)-\(name)"
        }
    }
}

extension View {
    /// 列表根视图挂这一个目的地即可，行内不再各自注册。
    func postListDestination(_ target: Binding<PostListTarget?>) -> some View {
        navigationDestination(item: target) { t in
            switch t {
            case .post(let post):
                PostDetailView(summary: post, initialFloor: post.targetFloor)
            case .user(let uid, let name):
                UserProfileView(uid: uid, name: name)
            }
        }
    }
}

/// 点头像/用户名进用户主页。导航一律回调给所在页面根视图的
/// 单一目的地（onTap），本视图不注册 navigationDestination。
/// uid 缺失但有用户名时按名直推（主页内解析 uid），不让
/// 头像/用户名变成不可点、更不落网页；两者都缺才原样显示。
struct UserProfileTap<Content: View>: View {
    var uid: Int?
    var name: String = ""
    var onTap: ((Int, String) -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @State private var go = false
    private var tappable: Bool { (uid ?? 0) > 0 || !name.isEmpty }
    var body: some View {
        if tappable, let onTap {
            Button { onTap(uid ?? 0, name) } label: { content() }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
        } else if tappable {
            // 无回调的散落场景（消息列表等）自带目的地兜底，
            // uid 为 0 时按名进主页解析。
            Button { go = true } label: { content() }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .navigationDestination(isPresented: $go) {
                    UserProfileView(uid: uid ?? 0, name: name)
                }
        } else {
            content()
        }
    }
}

struct RemoteImageView: View {
    var url: String; var maxHeight: CGFloat = 420
    /// 表情/贴纸图：照 NS Connect DetailImageLayout.fixedStickerHeight
    /// 固定高 65pt、宽按比例，左对齐跟在文字流后，不整宽放大。
    var sticker: Bool = false
    /// HTML 声明宽高（网页行内小图照声明尺寸）。
    var declaredWidth: Double? = nil
    var declaredHeight: Double? = nil
    /// 长图方形折叠只用于帖子正文/评论；私聊气泡等窄容器关掉，
    /// 保持原 maxHeight 封顶显示。
    var allowLongImageFold: Bool = true
    /// 图片外层 <a> 链接（如 [![alt](img)](url)）：单击优先
    /// 跳转链接，长按菜单仍可「查看大图」/「复制链接」。
    /// 无链接图片交互与此前完全一致（1.5）。
    var linkURL: String? = nil
    var onOpenLink: ((URL) -> Void)? = nil
    /// 全局图片尺寸缓存：图片被内存压力回收后占位高度仍保持
    /// 原尺寸，不塌陷成 120pt 引发滚动跳动（1.1.37）。
    @MainActor private static var sizeCache: [String: CGSize] = [:]
    @State private var image: UIImage?
    @State private var failed = false
    @State private var loadedURL: String
    @State private var retryTick = 0
    @State private var showPreview = false
    @State private var containerWidth: CGFloat = 0
    /// 长图是否已在帖子内原地展开完整高度（每图独立状态，
    /// 换 URL 时 load() 重置，不串图/不串帖）。
    @State private var expandedLongImage = false
    /// 直接订阅长图模式键值：设置页切换后返回帖子即时生效，
    /// 无关设置变化不触发图片视图重绘（1.2 sry 文档）。
    @AppStorage("set.longImageMode")
    private var longImageModeRaw = LongImageMode.square.rawValue
    /// 方形折叠预览最大边长（1.2 收敛至 260，长图下方
    /// 可直接露出一截评论区，不用翻屏）。
    private let longImageSquareCap: CGFloat = 260
    /// 缩略小图模式的最大宽、最大高与超细长图保底宽
    private let longImageThumbMaxWidth: CGFloat = 150
    private let longImageThumbMaxHeight: CGFloat = 260
    private let longImageThumbMinWidth: CGFloat = 100

    private var longImageMode: LongImageMode {
        LongImageMode(rawValue: longImageModeRaw) ?? .square
    }

    /// 缩略小图尺寸：常规长图等比完整展示；超细长图保底
    /// 100pt 宽顶部裁切，避免缩成细线难以点击。
    private func thumbMetrics(ratio: CGFloat,
                              maxW: CGFloat) -> (size: CGSize, needsCrop: Bool) {
        let capW = min(maxW, longImageThumbMaxWidth)
        let capH = longImageThumbMaxHeight
        let fitH = min(capH, capW * ratio)
        let fitW = fitH / max(ratio, 0.01)
        let minW = min(capW, longImageThumbMinWidth)
        if fitW < minW {
            return (CGSize(width: minW, height: capH), true)
        }
        return (CGSize(width: fitW, height: fitH), false)
    }

    init(url: String, maxHeight: CGFloat = 420, sticker: Bool = false,
         declaredWidth: Double? = nil, declaredHeight: Double? = nil,
         allowLongImageFold: Bool = true,
         linkURL: String? = nil,
         onOpenLink: ((URL) -> Void)? = nil) {
        self.url = url
        self.maxHeight = maxHeight
        self.sticker = sticker
        self.declaredWidth = declaredWidth
        self.declaredHeight = declaredHeight
        self.allowLongImageFold = allowLongImageFold
        self.linkURL = linkURL
        self.onOpenLink = onOpenLink
        // 首帧同步命中内存缓存：滚动复现时直接出图，不闪转圈、
        // 不塌陷高度（1.1.37 滑到底跳回一楼修复）。
        let abs = url.hasPrefix("http") ? url
            : (url.hasPrefix("//") ? "https:" + url : NSConfig.base + url)
        if let cached = ImageLoader.shared.cachedSync(url: abs, maxPixel: 2400) {
            _image = State(initialValue: cached)
            _loadedURL = State(initialValue: url)
        } else {
            _image = State(initialValue: nil)
            _loadedURL = State(initialValue: "")
        }
    }
    var body: some View {
        // 切 Tab/复现时同步查内存缓存首帧出图，不等 .task
        // 异步调度闪转圈（1.5 Tabs 预加载文档）。
        let displayImage = (loadedURL == url ? image : nil)
            ?? ImageLoader.shared.cachedSync(url: absoluteURL, maxPixel: 2400)
        Group {
            if let image = displayImage {
                // 普通图不放大：照 NS Connect scaledSize scale=min(1,…)
                // 显示宽不超过原图宽（声明宽优先），小图不再撑满整宽；
                // 大图整宽、高上限 420 等比缩小。SVG 徽章按原始宽高比
                // 显示，scaledToFit 不裁边、小高度圆角收敛不裁成胶囊
                // （sry 2026-12-12 SVG 徽章修复说明）。
                // 长图（高宽比 >= 1.5 且满宽高明显超方形边长）默认
                // 方形显示上半部分 + 底部渐变 +「长图」标签，右上角
                // 「展开/收起」原地展开完整高度，点图片本体仍全屏灯箱
                // （sry 2026-12-13 长图方形折叠文档）。
                GeometryReader { geo in
                    let maxW = max(geo.size.width, 1)
                    let longImage = isLongImage(image, maxWidth: maxW)
                    let mode = longImageMode
                    let collapsedLong = longImage && mode == .square
                        && !expandedLongImage
                    let isThumbMode = longImage && mode == .thumb
                    let imgRatio = max(image.size.height, 1)
                        / max(image.size.width, 1)
                    let thumbNeedsCrop = isThumbMode
                        && thumbMetrics(ratio: imgRatio, maxW: maxW).needsCrop
                    let size = resolvedSize(for: image, maxWidth: maxW)
                    let corner: CGFloat = sticker ? 6 : (size.height <= 40 ? min(4, size.height / 5) : 12)
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if collapsedLong || thumbNeedsCrop {
                                // 折叠态/超细长缩略图：顶部对齐填满视口，
                                // 展示上半部分
                                Image(uiImage: image).resizable().scaledToFill()
                                    .frame(width: size.width, height: size.height,
                                           alignment: .top)
                                    .clipped()
                            } else {
                                Image(uiImage: image).resizable().scaledToFit()
                                    .frame(width: size.width, height: size.height)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            if collapsedLong {
                                // 三段柔和渐变 + 居中毛玻璃胶囊
                                // （1.2 长图折叠精修）；不拦截点击，
                                // 点图片本体仍进全屏缩放。
                                ZStack(alignment: .bottom) {
                                    LinearGradient(
                                        colors: [
                                            Color.black.opacity(0),
                                            Color.black.opacity(0.52),
                                            Color.black.opacity(0.82)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(height: 76)
                                    HStack(spacing: 5) {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right.circle")
                                            .font(.system(size: 11, weight: .semibold))
                                        Text("长图 · 点击看全图缩放")
                                            .font(.system(size: 11.5, weight: .semibold))
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.18), in: Capsule())
                                    .overlay(
                                        Capsule().stroke(Color.white.opacity(0.28), lineWidth: 0.6)
                                    )
                                    .padding(.bottom, 11)
                                }
                                .allowsHitTesting(false)
                            } else if isThumbMode {
                                thumbOverlay
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let target = resolvedLinkURL {
                                openLinkedTarget(target)
                            } else {
                                showPreview = true
                            }
                        }
                        // 右上角原地「展开 / 收起」：仅方形遮罩模式，
                        // 独立 Button，点击不触发全屏预览。
                        if longImage && mode == .square {
                            Button {
                                withAnimation(.spring(response: 0.32,
                                                      dampingFraction: 0.86)) {
                                    expandedLongImage.toggle()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: expandedLongImage
                                          ? "arrow.down.right.and.arrow.up.left"
                                          : "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 10, weight: .bold))
                                    Text(expandedLongImage ? "收起" : "展开")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Color.black.opacity(0.62), in: Capsule())
                                .overlay(Capsule().stroke(
                                    Color.white.opacity(0.22), lineWidth: 0.6))
                            }
                            .buttonStyle(.plain)
                            .padding(10)
                            .accessibilityLabel(expandedLongImage
                                                ? "收起长图" : "展开长图")
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: corner,
                                                style: .continuous))
                    .modifier(LinkedImageContextMenu(
                        targetURL: resolvedLinkURL,
                        onOpenLink: { openLinkedTarget($0) },
                        onPreview: { showPreview = true }
                    ))
                    .frame(maxWidth: .infinity,
                           alignment: sticker || isThumbMode || size.width < maxW
                               ? .leading : .center)
                }
                .frame(height: displayHeight)
            } else if failed {
                Label("图片加载失败，点击重试", systemImage: "photo")
                    .font(.footnote).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 18)
                    .background(Color.secondary.opacity(0.08)).cornerRadius(10)
                    .onTapGesture { retryTick += 1 }
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 24)
            }
        }
        // 实测容器宽：窄容器（引用/楼中楼）高度按容器宽算，
        // 不再按整屏宽算高导致留白/裁切。
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { if g.size.width > 0 { containerWidth = g.size.width } }
                    .onChange(of: g.size.width) { _, w in
                        if w > 0 { containerWidth = w }
                    }
            }
        )
        .task(id: "\(url)#\(retryTick)") { await load() }
        .onChange(of: longImageModeRaw) { _, _ in
            expandedLongImage = false
        }
        .fullScreenCover(isPresented: $showPreview) {
            ImageLightboxView(url: absoluteURL, initialImage: image)
        }
    }
    /// 缩略小图底部渐变 +「长图」胶囊（拆小视图防类型推断超时）
    private var thumbOverlay: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [Color.black.opacity(0), Color.black.opacity(0.45)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 36)
            HStack(spacing: 3) {
                Image(systemName: "photo.on.rectangle")
                    .font(.system(size: 9, weight: .semibold))
                Text("长图")
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.black.opacity(0.58), in: Capsule())
            .padding(.bottom, 7)
        }
        .allowsHitTesting(false)
    }
    private var resolvedLinkURL: URL? {
        guard let raw = linkURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return RichLink.resolved(raw)
    }
    private func openLinkedTarget(_ target: URL) {
        if let onOpenLink {
            onOpenLink(target)
        } else {
            ExternalLinkOpener.open(target)
        }
    }
    private var absoluteURL: String {
        if url.hasPrefix("http") || url.lowercased().hasPrefix("data:") { return url }
        if url.hasPrefix("//") { return "https:" + url }
        // 无前导 / 的相对路径补斜杠（1.5）。
        return NSConfig.base + (url.hasPrefix("/") ? url : "/" + url)
    }
    private func naturalWidth(for image: UIImage) -> CGFloat {
        let imgW = max(image.size.width, 1)
        let imgH = max(image.size.height, 1)
        if let dw = declaredWidth, dw > 0 {
            return CGFloat(dw)
        } else if let dh = declaredHeight, dh > 0 {
            // 只声明高度时按声明高等比算宽（徽章常见形态）
            return CGFloat(dh) * imgW / imgH
        } else {
            return imgW
        }
    }
    /// 长图判定：非贴纸、高宽比 >= 1.5、满宽完整高度超过
    /// 方形边长 1.15 倍。声明小高度的 SVG 徽章/行内小图排除，
    /// 私聊等关掉折叠的场景排除。
    private func isLongImage(_ image: UIImage, maxWidth: CGFloat) -> Bool {
        guard allowLongImageFold, !sticker else { return false }
        if let dh = declaredHeight, dh > 0, dh <= 60 { return false }
        let imgW = max(image.size.width, 1)
        let imgH = max(image.size.height, 1)
        guard imgH / imgW >= 1.5 else { return false }
        let w = min(maxWidth, max(naturalWidth(for: image), 1))
        let fullH = w * imgH / imgW
        let squareSide = min(w, longImageSquareCap)
        return fullH > squareSide * 1.15
    }
    private func resolvedSize(for image: UIImage, maxWidth: CGFloat) -> CGSize {
        let imgW = max(image.size.width, 1)
        let imgH = max(image.size.height, 1)
        if sticker {
            // 贴纸固定高 65pt、宽按比例；容器更窄时等比缩小，
            // 不拉伸变形。
            let w = min(maxWidth, 65 * imgW / imgH)
            return CGSize(width: w, height: w * imgH / imgW)
        }
        let w = min(maxWidth, max(naturalWidth(for: image), 1))
        var h = w * imgH / imgW
        if isLongImage(image, maxWidth: maxWidth) {
            switch longImageMode {
            case .square:
                if expandedLongImage {
                    // 展开态：铺满宽度按原比例完整高度，不做 420 压缩
                    return CGSize(width: w, height: h)
                }
                // 折叠态：方形展示上半部分
                return CGSize(width: w, height: min(w, longImageSquareCap))
            case .thumb:
                return thumbMetrics(ratio: imgH / imgW, maxW: w).size
            case .full:
                return CGSize(width: w, height: h)
            }
        }
        var width = w
        if h > maxHeight {
            h = maxHeight
            width = h * imgW / imgH
        }
        return CGSize(width: width, height: h)
    }
    private var displayHeight: CGFloat {
        let width = containerWidth > 0
            ? containerWidth : UIScreen.main.bounds.width - 32
        if let image, loadedURL == url {
            return resolvedSize(for: image, maxWidth: width).height
        }
        if let cached = ImageLoader.shared.cachedSync(
            url: absoluteURL, maxPixel: 2400) {
            return resolvedSize(for: cached, maxWidth: width).height
        }
        // 未出图时优先复用尺寸缓存高度，杜绝 360→120 塌陷；
        // 长图折叠/展开与声明小图排除规则与 isLongImage 一致。
        if let cachedSize = Self.sizeCache[absoluteURL], !sticker {
            let ratio = max(cachedSize.height, 1) / max(cachedSize.width, 1)
            var w = min(width, max(cachedSize.width, 1))
            if let dw = declaredWidth, dw > 0 { w = min(width, CGFloat(dw)) }
            else if let dh = declaredHeight, dh > 0 {
                w = min(width, CGFloat(dh) / ratio)
            }
            let fullH = w * ratio
            let declaredSmall = (declaredHeight ?? 0) > 0
                && (declaredHeight ?? 0) <= 60
            if allowLongImageFold, !declaredSmall, ratio >= 1.5,
               fullH > min(w, longImageSquareCap) * 1.15 {
                switch longImageMode {
                case .square:
                    return expandedLongImage
                        ? fullH : min(w, longImageSquareCap)
                case .thumb:
                    return thumbMetrics(ratio: ratio, maxW: w).size.height
                case .full:
                    return fullH
                }
            }
            return min(fullH, maxHeight)
        }
        return sticker ? 65 : 120
    }
    private func load() async {
        // 已加载同一张图绝不再置 nil，避免重闪转圈与滚动跳动
        // （1.1.37）；仅 URL 真的改变时才重置，不闪上一张图。
        if image != nil, loadedURL == url {
            if let image { Self.sizeCache[absoluteURL] = image.size }
            return
        }
        let requested = url
        if loadedURL != requested {
            image = nil; loadedURL = ""; expandedLongImage = false
        }
        failed = false
        // 首帧未命中时再同步查一次内存缓存（可能刚被别处加载）。
        if let cached = ImageLoader.shared.cachedSync(
            url: absoluteURL, maxPixel: 2400) {
            Self.sizeCache[absoluteURL] = cached.size
            image = cached
            loadedURL = requested
            return
        }
        // maxPixel 2400：避免超长测评图下采样过狠小字发虚，
        // 普通小图不会被放大。
        let result = await ImageLoader.shared.image(url: absoluteURL, maxPixel: 2400)
        guard !Task.isCancelled, requested == url else { return }
        if let result { Self.sizeCache[absoluteURL] = result.size }
        image = result
        loadedURL = requested
        failed = result == nil
    }
}

/// 带链接图片长按菜单：单击已跳转链接，长按保留打开链接 /
/// 查看大图 / 复制链接；无链接图片不挂菜单（1.5）。
private struct LinkedImageContextMenu: ViewModifier {
    let targetURL: URL?
    let onOpenLink: (URL) -> Void
    let onPreview: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if let target = targetURL {
            content.contextMenu {
                Button {
                    onOpenLink(target)
                } label: {
                    Label("打开链接", systemImage: "safari")
                }
                Button {
                    onPreview()
                } label: {
                    Label("查看大图", systemImage: "photo")
                }
                Button {
                    UIPasteboard.general.string = target.absoluteString
                } label: {
                    Label("复制链接", systemImage: "doc.on.doc")
                }
            }
        } else {
            content
        }
    }
}

// MARK: - Post row (screenshot style)
struct PostRow: View {
    var post: PostSummary
    var titleLines: Int = 3
    /// 主页主题帖等场景：上下留白再收一档（仍随布局大小联动）。
    var dense: Bool = false
    /// 是否显示左侧头像与用户名（收藏列表等无作者字段的场景设为 false）。
    var showAuthor: Bool = true
    /// 已读状态由父列表传入值类型，避免每行订阅 LocalStore
    /// 被 history/favoriteMeta 等字段变动波及全行重绘；
    /// 未传入时读 LocalStore.shared（父视图重绘时刷新）。
    var isRead: Bool? = nil
    /// 点行进详情，头像/用户名区域也一样只进帖子（sry 2026-12-12
    /// 更正：不要从帖子外面进入个人主页，主页入口只在帖子内部）。
    var onOpen: (() -> Void)? = nil
    @EnvironmentObject var settings: AppSettings
    private var readFlag: Bool {
        isRead ?? LocalStore.shared.readIDs.contains(post.id)
    }
    private var hasMetaRow: Bool {
        (showAuthor && !post.author.isEmpty)
            || !metaRest.isEmpty
            || post.countsKnown != false
    }
    var body: some View {
        HStack(alignment: .top, spacing: 12 * settings.layout) {
            if showAuthor {
                AvatarView(uid: post.authorUID, pageURL: post.avatarURL,
                           size: 38 * settings.layout * (dense ? 0.88 : 1), name: post.author)
            }
            VStack(alignment: .leading, spacing: 6.5 * settings.layout) {
                HStack(alignment: .top, spacing: 6) {
                    if post.locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary.opacity(0.8))
                            .padding(.top, 3)
                    }
                    Text(post.title)
                        .font(settings.font(15.5 * settings.layoutFontScale, weight: readFlag ? .regular : .medium))
                        .lineSpacing(3.2)
                        .foregroundColor(readFlag ? .secondary : .primary)
                        .lineLimit(titleLines)
                    if post.pinned {
                        Image(systemName: "bookmark.fill")
                            .foregroundColor(settings.accent.opacity(0.9))
                            .font(.system(size: 12.5))
                            .padding(.top, 3)
                    }
                    // 阅读等级徽标（发帖人设置）：Lv.1–Lv.6 / 私密，公开不显示
                    if let r = post.requiredLevel, r > 0 {
                        Text(r == 255 ? "私密" : "Lv.\(r)")
                            .font(.system(size: 10.5, weight: .medium)).foregroundColor(settings.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(settings.accent.opacity(0.11)).cornerRadius(4)
                            .padding(.top, 1.5)
                    }
                }
                if hasMetaRow {
                    HStack(spacing: 4) {
                        if showAuthor, !post.author.isEmpty {
                            Text(post.author)
                                .font(settings.font(12 * settings.layoutFontScale))
                                .foregroundColor(.secondary.opacity(0.9))
                                .lineLimit(1)
                        }
                        if !metaRest.isEmpty {
                            Text(metaRest)
                                .font(settings.font(12 * settings.layoutFontScale))
                                .foregroundColor(.secondary.opacity(0.78))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        if post.countsKnown != false {
                            Image(systemName: "eye")
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary.opacity(0.7))
                            Text(formatCount(post.views))
                                .font(settings.font(12 * settings.layoutFontScale).monospacedDigit())
                                .foregroundColor(.secondary.opacity(0.78))
                            Image(systemName: "bubble.right")
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary.opacity(0.7))
                                .padding(.leading, 4)
                            Text(verbatim: String(post.comments))
                                .font(settings.font(12 * settings.layoutFontScale).monospacedDigit())
                                .foregroundColor(.secondary.opacity(0.82))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, (dense ? 10 : 13) * settings.layout)
        .contentShape(Rectangle())
        .onTapGesture { onOpen?() }
        // 长按 Peek & Pop：浮出主楼正文预览卡片 + 快捷操作；
        // 普通点按仍直接进帖子，不与列表点击/左滑返回冲突。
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
    private var metaRest: String {
        // 优先用绝对时间戳动态计算相对时间，避免静态文案在列表停留或缓存时停滞；
        // 无时间戳时再对历史/收藏缓存里的 timeText 做格式统一。
        let timeLabel = post.createdAt.map { relativeEnglish(from: $0) } ?? englishRelative(post.timeText)
        let rest = [timeLabel, post.category].filter { !$0.isEmpty }.joined(separator: " · ")
        if rest.isEmpty { return "" }
        return (showAuthor && !post.author.isEmpty) ? "· \(rest)" : rest
    }
}

// MARK: - 徽标（颜色固定，不随配色变：楼主/等级橙、特殊标签粉、Lv0 红）
struct OPBadge: View {
    var body: some View {
        Text("楼主").font(.system(size: 11, weight: .medium)).foregroundColor(.orange)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.orange.opacity(0.14)).cornerRadius(5)
            .fixedSize()
    }
}
struct LevelBadge: View {
    var level: Int
    var joinedDays: Int? = nil
    var body: some View {
        let c: Color = level == 0 ? .red : .orange
        Text(verbatim: joinedDays.map { "Lv \(level) · \($0)天" } ?? "Lv \(level)")
            .font(.system(size: 11, weight: .medium)).foregroundColor(c)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(c.opacity(0.14)).cornerRadius(5)
            .fixedSize()
    }
}
struct RoleBadge: View {
    var text: String
    /// 处罚红标（禁言/违规/封禁/骗子）点击回调，跳管理记录
    /// 自动检索该用户；普通标签不响应（1.5）。
    var onBanTap: (() -> Void)? = nil

    private enum Tone {
        case critical   // 骗子（强红底白字）
        case banned     // 违规禁止、临时禁言、封禁（红字浅红底）
        case inactive   // 已停用、管理(退休)（灰字浅灰底）
        case staff      // 服主、管理、版主（粉字浅粉底）
        case detective  // 侦探（靛蓝）
        case dev        // Dev（蓝色）
        case escrow     // 交易中介（青绿）
        case community  // 活跃、博主、频道主（橙色）
        case custom     // 商家名及其他未来新增标签（柔和品红兜底）
    }

    private var tone: Tone {
        let normalized = text
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = normalized.lowercased()

        if normalized.contains("骗子") { return .critical }
        if normalized.contains("违规") || normalized.contains("禁止")
            || normalized.contains("禁言") || normalized.contains("封禁") {
            return .banned
        }
        if normalized.contains("停用") || normalized.contains("退休") {
            return .inactive
        }
        if normalized == "服主" || normalized == "管理" || normalized.contains("版主") {
            return .staff
        }
        if normalized.contains("侦探") { return .detective }
        if lower == "dev" { return .dev }
        if normalized.contains("中介") { return .escrow }
        if normalized == "活跃" || normalized.contains("博主") || normalized.contains("频道主") {
            return .community
        }
        return .custom
    }

    private var fgColor: Color {
        switch tone {
        case .critical:  return .white
        case .banned:    return .red
        case .inactive:  return .secondary
        case .staff:     return .pink
        case .detective: return .indigo
        case .dev:       return .blue
        case .escrow:    return .teal
        case .community: return .orange
        case .custom:    return .pink
        }
    }

    private var bgColor: Color {
        switch tone {
        case .critical:  return .red
        case .banned:    return Color.red.opacity(0.14)
        case .inactive:  return Color.secondary.opacity(0.14)
        case .staff:     return Color.pink.opacity(0.14)
        case .detective: return Color.indigo.opacity(0.14)
        case .dev:       return Color.blue.opacity(0.14)
        case .escrow:    return Color.teal.opacity(0.14)
        case .community: return Color.orange.opacity(0.14)
        case .custom:    return Color.pink.opacity(0.14)
        }
    }

    private var isPenaltyTag: Bool {
        tone == .critical || tone == .banned
    }

    @ViewBuilder
    private var labelView: some View {
        HStack(spacing: 2) {
            Text(text)
                .font(.system(size: 11, weight: isPenaltyTag ? .semibold : .medium))
            if isPenaltyTag, onBanTap != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .opacity(0.75)
            }
        }
        .foregroundColor(fgColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(bgColor)
        .cornerRadius(5)
        .fixedSize()
    }

    var body: some View {
        if isPenaltyTag, let onBanTap {
            Button(action: onBanTap) { labelView }
                .buttonStyle(.plain)
        } else {
            labelView
        }
    }
}

/// 特殊标签一排（紧跟等级天数后显示；高危警示标签置前，其余保持原语义顺序）。
struct RoleBadges: View {
    var roles: [String]
    var onBanTap: (() -> Void)? = nil

    private var sortedRoles: [String] {
        roles.sorted { priority($0) < priority($1) }
    }

    private func priority(_ text: String) -> Int {
        if text.contains("骗子") { return 0 }
        if text.contains("违规") || text.contains("禁止") || text.contains("禁言") || text.contains("封禁") { return 1 }
        if text.contains("停用") { return 2 }
        if text == "服主" || text == "管理" || text.contains("版主") { return 3 }
        if text.contains("中介") || text.contains("侦探") || text.lowercased() == "dev" { return 4 }
        return 5
    }

    var body: some View {
        ForEach(sortedRoles, id: \.self) {
            RoleBadge(text: $0, onBanTap: onBanTap)
        }
    }
}

// MARK: - Content blocks renderer
struct BlocksView: View {
    var blocks: [ContentBlock]
    /// @提及点击回调（uid, name）：导航由详情根视图统一接，
    /// 不能在每条评论的 BlocksView 里各自注册 navigationDestination
    /// （LazyVStack 里多份注册会互相冲突、点不动）。
    var onMention: ((Int, String) -> Void)? = nil
    /// 站内帖子链接（/post-{id}）点击回调；为空时走系统打开绝对链接。
    var onPost: ((Int) -> Void)? = nil
    @EnvironmentObject var settings: AppSettings
    @State private var webSheet: WebSheetURL?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { b in
                switch b.kind {
                case .paragraph:
                    if let link = b.linkURL,
                       let u = RichLink.resolved(link) {
                        // 整段链接同样走委托拦截：站内进 app，外链才出浏览器
                        richView(Self.linkAttr(b.text, u, color: settings.accent), size: 16,
                                 color: settings.accent, lineSpacing: 4)
                    } else {
                        richView(richText(b), size: 16, lineSpacing: 4)
                    }
                case .heading(let lvl):
                    richView(richText(b), size: lvl <= 2 ? 20 : 17, weight: .bold)
                case .code:
                    CodeBlockView(text: b.text)
                case .ansiCode:
                    ANSITerminalView(raw: b.text)
                case .tabs(let tabs):
                    MagicTabsView(tabs: tabs, onMention: onMention, onPost: onPost)
                case .quote:
                    HStack(alignment: .top, spacing: 8) {
                        Rectangle().fill(settings.accent.opacity(0.65)).frame(width: 3)
                        richView(richText(b), size: 15, color: .secondary)
                    }
                case .image:
                    if let u = b.imageURL {
                        RemoteImageView(url: u, sticker: b.sticker,
                                        declaredWidth: b.imageWidth,
                                        declaredHeight: b.imageHeight,
                                        linkURL: b.linkURL,
                                        onOpenLink: { handleLink($0) })
                    }
                case .video:
                    if let u = b.imageURL {
                        InlineVideoView(
                            url: u,
                            posterURL: b.text.isEmpty ? nil : b.text,
                            isSticker: b.sticker,
                            declaredWidth: b.imageWidth,
                            declaredHeight: b.imageHeight
                        )
                    }
                case .embed:
                    if let u = b.imageURL {
                        InlineEmbedVideoView(
                            embedURL: u,
                            watchURL: b.linkURL,
                            title: b.text,
                            declaredWidth: b.imageWidth,
                            declaredHeight: b.imageHeight,
                            onOpenLink: { handleLink($0) }
                        )
                    }
                case .vote(let voteID):
                    VoteCardView(voteID: voteID)
                case .table:
                    MarkdownTableBlockView(raw: b.text,
                                           onOpenLink: { handleLink($0) })
                case .listItem:
                    richView(richText(b), size: 16).padding(.leading, 6)
                case .divider:
                    Divider()
                case .taskItem(let done):
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: done ? "checkmark.square.fill" : "square")
                            .foregroundColor(done ? settings.accent : .secondary)
                        richView(richText(b), size: 16,
                                 color: done ? .secondary : .primary)
                    }.padding(.leading, 6)
                case .details(let title):
                    CollapsibleDetailsBlock(title: title) {
                        containerBody(b, size: 15, color: .secondary)
                    }
                case .callout(let rawMeta):
                    CalloutBlockView(rawMeta: rawMeta) {
                        containerBody(b, size: 15)
                    }
                }
            }
        }
        .sheet(item: $webSheet) { w in
            NavigationStack {
                SiteWebView(url: w.url)
                    .navigationTitle("NodeSeek").navigationBarTitleDisplayMode(.inline)
                    .navigationBarItems(trailing: Button("关闭") { webSheet = nil })
            }
        }
    }
    /// 富文本统一入口：UITextView 委托拦截链接（照 NS Connect
    /// DetailRichTextView 的 linkTapHandler 委托路线），不靠 SwiftUI
    /// Text + openURL 环境——真机上 @ 仍落到系统浏览器打开网页。
    private func richView(_ attr: AttributedString, size: CGFloat,
                          weight: UIFont.Weight = .regular,
                          color: Color = .primary,
                          lineSpacing: CGFloat = 0) -> some View {
        RichTextUIView(attr: attr, size: size, weight: weight, color: color,
                       linkColor: settings.accent,
                       lineSpacing: lineSpacing) { url in
            handleLink(url)
        }
    }
    private func handleLink(_ url: URL) {
        if RichLink.handle(url, onMention: onMention, onPost: onPost,
                           onInternalWeb: { webSheet = WebSheetURL(url: $0) }) != nil {
            return
        }
        ExternalLinkOpener.open(url)
    }
    private static func linkAttr(_ text: String, _ url: URL, color: Color) -> AttributedString {
        var a = AttributedString(text)
        a.link = url
        a.foregroundColor = color
        return a
    }
    /// 正文富文本：Markdown 渲染后把 @用户名 标橙色并挂主页链接。
    /// uid 优先用解析层从 HTML @链接（/space/{uid}）提取的映射；
    /// 纯文本 @ 走 seekly://mention/{name} 点击时按名解析。
    /// 邮箱（@ 前是字母数字/./%）、行内代码、已有链接里的 @ 不误伤。
    private func richText(_ b: ContentBlock) -> AttributedString {
        RichTextStyle.attributed(b.text, mentions: b.mentions)
    }
    /// 折叠/Callout 正文：解析层把图片编码成 Markdown 图片行，
    /// 这里拆行出图（点击预览与正文图一致），文本段走富文本
    /// （@/链接行为与正文一致）。
    @ViewBuilder
    private func containerBody(_ b: ContentBlock, size: CGFloat,
                               color: Color = .primary) -> some View {
        let segments = Self.bodySegments(b.text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                switch seg {
                case .text(let t):
                    richView(RichTextStyle.attributed(t, mentions: b.mentions),
                             size: size, color: color)
                case .code(let raw, let isANSI):
                    if isANSI || raw.contains("\u{1B}[") {
                        ANSITerminalView(raw: raw)
                    } else {
                        CodeBlockView(text: raw)
                    }
                case .vote(let voteID):
                    VoteCardView(voteID: voteID)
                case .image(let u, let link):
                    let low = u.lowercased()
                    RemoteImageView(url: u,
                                    sticker: low.contains("/sticker/")
                                        || low.contains("/emoji/"),
                                    linkURL: link,
                                    onOpenLink: { handleLink($0) })
                }
            }
        }
    }
    private enum BodySegment {
        case text(String)
        case code(String, isANSI: Bool)
        case image(String, linkURL: String?)
        case vote(Int)
    }
    private static func bodySegments(_ text: String) -> [BodySegment] {
        var out: [BodySegment] = []
        var buf: [String] = []
        var inCode = false
        var codeFenceLen = 0
        var codeIsANSI = false
        var codeBuf: [String] = []

        func flush() {
            let t = buf.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(.text(t)) }
            buf = []
        }
        func flushCode() {
            var joined = codeBuf.joined(separator: "\n")
            while joined.hasSuffix("\n") { joined.removeLast() }
            if !joined.isEmpty {
                out.append(.code(joined, isANSI: codeIsANSI))
            }
            codeBuf = []
            inCode = false
            codeFenceLen = 0
            codeIsANSI = false
        }
        func leadingBacktickCount(_ s: String) -> Int {
            var count = 0
            for ch in s {
                if ch == "`" { count += 1 } else { break }
            }
            return count
        }

        let linkedImgRe = try? NSRegularExpression(
            pattern: #"^\[!\[[^\]]*\]\(([^)\s]+)\)\]\(([^)\s]+)\)$"#
        )
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // 围栏代码块内部严格保留原始前导空格与空行，确保脚本表格/终端输出对齐
            if inCode {
                let ticks = leadingBacktickCount(trimmed)
                if ticks >= codeFenceLen,
                   trimmed.dropFirst(ticks).trimmingCharacters(in: .whitespaces).isEmpty {
                    flushCode()
                } else {
                    codeBuf.append(line)
                }
                continue
            }
            let ticks = leadingBacktickCount(trimmed)
            if ticks >= 3 {
                let info = trimmed.dropFirst(ticks)
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                flush()
                inCode = true
                codeFenceLen = ticks
                codeIsANSI = info.contains("ansi")
                codeBuf = []
                continue
            }

            let t = trimmed
            let ns = t as NSString
            if let m = linkedImgRe?.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
               m.range(at: 1).location != NSNotFound,
               m.range(at: 2).location != NSNotFound {
                let imgU = ns.substring(with: m.range(at: 1))
                    .trimmingCharacters(in: .whitespaces)
                let linkU = ns.substring(with: m.range(at: 2))
                    .trimmingCharacters(in: .whitespaces)
                if !imgU.isEmpty {
                    flush()
                    out.append(.image(imgU, linkURL: linkU.isEmpty ? nil : linkU))
                    continue
                }
            }
            // 折叠/Callout 内的投票标记拆成投票卡片，不漏裸文本（1.6）。
            if t.lowercased().contains("nsapp://vote"),
               let voteRe = try? NSRegularExpression(
                   pattern: #"(?:\[[^\]]*\]\(\s*nsapp://vote\?id=(\d+)[^)]*\)|nsapp://vote\?id=(\d+))"#,
                   options: [.caseInsensitive]) {
                let vns = t as NSString
                let vmatches = voteRe.matches(in: t, range: NSRange(location: 0, length: vns.length))
                if !vmatches.isEmpty {
                    flush()
                    var cursor = 0
                    for m in vmatches {
                        if m.range.location > cursor {
                            let before = vns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if !before.isEmpty { out.append(.text(before)) }
                        }
                        let idRange = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
                        if idRange.location != NSNotFound,
                           let voteID = Int(vns.substring(with: idRange)), voteID > 0 {
                            out.append(.vote(voteID))
                        }
                        cursor = m.range.location + m.range.length
                    }
                    if cursor < vns.length {
                        let tail = vns.substring(from: cursor)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !tail.isEmpty { out.append(.text(tail)) }
                    }
                    continue
                }
            }
            if t.hasPrefix("!["), let mid = t.range(of: "]("), t.hasSuffix(")") {
                let u = String(t[mid.upperBound..<t.index(before: t.endIndex)])
                    .trimmingCharacters(in: .whitespaces)
                if !u.isEmpty {
                    flush()
                    out.append(.image(u, linkURL: nil))
                    continue
                }
            }
            buf.append(line)
        }
        if inCode { flushCode() }
        flush()
        return out
    }
}

/// 等宽不折行代码块：横向滚动保留脚本表格/测评报告严格对齐，右上角支持一键复制。
private struct CodeBlockView: View {
    let text: String
    @State private var copied = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: true) {
                Text(text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.top, 26)
                    .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            Button {
                UIPasteboard.general.string = text
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copied = false
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                    Text(copied ? "已复制" : "复制")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(6)
        }
    }
}

// MARK: - 折叠块与 Callout 提示框（post-255160 五色规范）
// 折叠状态是块内 @State，块 id 每次解析新生成，状态不串帖、
// 刷新后回默认（details 收起，Callout 按 +/- 决定）。
private struct CollapsibleDetailsBlock<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @EnvironmentObject var settings: AppSettings
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text(title)
                        .font(settings.font(15, weight: .semibold))
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.leading)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider().padding(.horizontal, 12)
                content()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct CalloutBlockView<Content: View>: View {
    let rawMeta: String
    @ViewBuilder let content: () -> Content
    @EnvironmentObject var settings: AppSettings
    @State private var isExpanded: Bool

    private let kind: String
    private let displayTitle: String
    private let collapsible: Bool

    init(rawMeta: String, @ViewBuilder content: @escaping () -> Content) {
        self.rawMeta = rawMeta
        self.content = content

        // meta 编码：NOTE / NOTE-（默认收起）/ NOTE+（默认展开
        // 可折叠）/ NOTE+|自定义标题，解析层与 Markdown 预览共用。
        let parts = rawMeta.split(separator: "|", maxSplits: 1).map(String.init)
        var head = parts.first ?? "NOTE"
        var fold: Character? = nil
        if head.hasSuffix("+") || head.hasSuffix("-") {
            fold = head.removeLast()
        }
        let upper = head.trimmingCharacters(in: .whitespaces).uppercased()
        self.kind = upper
        self.collapsible = (fold != nil)
        self._isExpanded = State(initialValue: fold != "-")

        if parts.count > 1, !parts[1].isEmpty {
            self.displayTitle = parts[1]
        } else {
            switch upper {
            case "NOTE": self.displayTitle = "Note"
            case "TIP": self.displayTitle = "Tip"
            case "IMPORTANT": self.displayTitle = "Important"
            case "WARNING": self.displayTitle = "Warning"
            case "CAUTION": self.displayTitle = "Caution"
            default: self.displayTitle = upper.isEmpty ? "Note" : upper
            }
        }
    }

    private var accentColor: Color {
        switch kind {
        case "NOTE": return Color(red: 9/255, green: 105/255, blue: 218/255)
        case "TIP": return Color(red: 26/255, green: 127/255, blue: 55/255)
        case "IMPORTANT": return Color(red: 130/255, green: 80/255, blue: 223/255)
        case "WARNING": return Color(red: 154/255, green: 103/255, blue: 0/255)
        case "CAUTION": return Color(red: 207/255, green: 34/255, blue: 46/255)
        default: return .orange
        }
    }

    private var iconName: String {
        switch kind {
        case "NOTE": return "info.circle"
        case "TIP": return "lightbulb"
        case "IMPORTANT": return "exclamationmark.bubble"
        case "WARNING": return "exclamationmark.triangle"
        case "CAUTION": return "exclamationmark.octagon"
        default: return "info.circle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if collapsible {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
                } label: {
                    headerRow
                }
                .buttonStyle(.plain)
            } else {
                headerRow
            }
            if isExpanded {
                content()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accentColor.opacity(0.06))
        .overlay(Rectangle().fill(accentColor).frame(width: 4), alignment: .leading)
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(accentColor)
            Text(displayTitle)
                .font(settings.font(14, weight: .bold))
                .foregroundColor(accentColor)
            Spacer()
            if collapsible {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(accentColor.opacity(0.8))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - 内联透明动图 / video 播放（1.5）

/// 内联透明动图 / `<video>` 播放器：轻量透明 WKWebView 原生
/// 支持 .webm（含透明通道）与 .mp4，自动静音循环播放，
/// 不拦截列表滑动手势、不出声（不打断后台音乐）。
struct InlineVideoView: View {
    var url: String
    var posterURL: String? = nil
    var isSticker: Bool = true
    var declaredWidth: Double? = nil
    var declaredHeight: Double? = nil

    @State private var naturalSize: CGSize = .zero

    private static func encoded(_ s: String) -> String {
        // 中文/空格 URL 百分比编码兜底（与图片链路一致），
        // 已有 % 转义与 URL 结构字符保留不二次编码。
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~:/?#[]@!$&'()*+,;=%")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func absolute(_ raw: String) -> String {
        if raw.hasPrefix("http") || raw.lowercased().hasPrefix("data:") {
            return encoded(raw)
        }
        if raw.hasPrefix("//") { return encoded("https:" + raw) }
        return encoded(NSConfig.base + (raw.hasPrefix("/") ? raw : "/" + raw))
    }

    private var absoluteURL: String { Self.absolute(url) }

    private var resolvedPosterURL: String? {
        guard let p = posterURL, !p.isEmpty else { return nil }
        return Self.absolute(p)
    }

    private func displaySize(maxWidth: CGFloat) -> CGSize {
        let maxW = max(maxWidth, 100)
        if let dw = declaredWidth, dw > 0, let dh = declaredHeight, dh > 0 {
            // 表情类封顶 120pt、大视频高封顶 280pt：声明尺寸
            // 过大（如 512）也不能撑满整宽（适配文档自然尺寸分支）。
            let capW: CGFloat = isSticker ? 120 : maxW
            let capH: CGFloat = isSticker ? 120 : 280
            let scale = min(1, capW / CGFloat(dw), capH / CGFloat(dh))
            return CGSize(width: CGFloat(dw) * scale,
                          height: CGFloat(dh) * scale)
        }
        if naturalSize.width > 0, naturalSize.height > 0 {
            let maxSide: CGFloat = isSticker ? 120 : min(maxW, 320)
            let maxH: CGFloat = isSticker ? 120 : 280
            let scale = min(maxSide / naturalSize.width,
                            maxH / naturalSize.height, 1)
            return CGSize(
                width: max(48, naturalSize.width * scale),
                height: max(48, naturalSize.height * scale)
            )
        }
        return isSticker ? CGSize(width: 112, height: 112)
            : CGSize(width: min(maxW, 280), height: 180)
    }

    var body: some View {
        let size = displaySize(maxWidth: UIScreen.main.bounds.width - 32)
        InlineVideoWebView(
            videoURL: absoluteURL,
            posterURL: resolvedPosterURL,
            onMetadata: { w, h in
                if w > 0, h > 0,
                   abs(naturalSize.width - w) > 1
                    || abs(naturalSize.height - h) > 1 {
                    naturalSize = CGSize(width: w, height: h)
                }
            }
        )
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: isSticker ? 8 : 12,
                                    style: .continuous))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct InlineVideoWebView: UIViewRepresentable {
    let videoURL: String
    let posterURL: String?
    let onMetadata: (CGFloat, CGFloat) -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL = ""
        var onMetadata: (CGFloat, CGFloat) -> Void
        init(onMetadata: @escaping (CGFloat, CGFloat) -> Void) {
            self.onMetadata = onMetadata
        }
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "videoMeta",
                  let dict = message.body as? [String: Any],
                  let w = dict["w"] as? Double,
                  let h = dict["h"] as? Double else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onMetadata(CGFloat(w), CGFloat(h))
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onMetadata: onMetadata) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsAirPlayForMediaPlayback = false
        cfg.userContentController.add(context.coordinator, name: "videoMeta")

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        // 手指划过动图不被 WebView 吞手势，列表滑动不卡手。
        wv.isUserInteractionEnabled = false
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        // 复用时刷新回调，避免闭包捕获旧的 @State。
        context.coordinator.onMetadata = onMetadata
        guard context.coordinator.loadedURL != videoURL else { return }
        context.coordinator.loadedURL = videoURL

        let escSrc = videoURL
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        let posterAttr: String = {
            guard let p = posterURL, !p.isEmpty else { return "" }
            let escP = p
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            return " poster=\"\(escP)\""
        }()

        let html = """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <style>
          html,body{margin:0;padding:0;width:100%;height:100%;background:transparent;overflow:hidden;display:flex;align-items:center;justify-content:flex-start;}
          video{width:100%;height:100%;object-fit:contain;background:transparent;display:block;}
        </style>
        </head>
        <body>
          <video autoplay loop muted playsinline webkit-playsinline disablepictureinpicture preload="auto"\(posterAttr) src="\(escSrc)"></video>
          <script>
            const v = document.querySelector('video');
            v.muted = true;
            v.volume = 0;
            function report(){
              if(v.videoWidth > 0 && v.videoHeight > 0){
                window.webkit?.messageHandlers?.videoMeta?.postMessage({w: v.videoWidth, h: v.videoHeight});
              }
            }
            v.addEventListener('loadedmetadata', report);
            v.play().catch(()=>{});
          </script>
        </body>
        </html>
        """
        wv.loadHTMLString(html, baseURL: URL(string: NSConfig.base + "/"))
    }

    static func dismantleUIView(_ wv: WKWebView, coordinator: Coordinator) {
        // 离屏/切页拆除时停播并释放：先暂停摘源，再清页面，
        // 移除消息处理器断开 coordinator 引用，不泄漏。
        wv.stopLoading()
        wv.evaluateJavaScript(
            "document.querySelectorAll('video').forEach(v=>{v.pause();v.removeAttribute('src');v.load();});",
            completionHandler: nil)
        wv.configuration.userContentController
            .removeScriptMessageHandler(forName: "videoMeta")
        wv.loadHTMLString("", baseURL: nil)
    }
}

// MARK: - 嵌入视频播放（iframe，1.6）

/// 嵌入视频播放器（Bilibili / YouTube 等 `<iframe>`）：
/// 16:9 内联 WKWebView 渲染（默认不自动播放，带
/// nodeseek.com Referer），下方「打开原视频」快捷跳转。
/// WebView 仅用于嵌入播放器这一窄例外，列表/详情仍原生。
struct InlineEmbedVideoView: View {
    var embedURL: String
    var watchURL: String? = nil
    var title: String = "嵌入视频"
    var declaredWidth: Double? = nil
    var declaredHeight: Double? = nil
    var onOpenLink: ((URL) -> Void)? = nil

    private var aspectRatio: CGFloat {
        if let w = declaredWidth, let h = declaredHeight, w > 0, h > 0 {
            let r = CGFloat(w / h)
            return min(max(r, 0.5), 2.2)
        }
        return 16.0 / 9.0
    }

    private var resolvedWatchURL: URL? {
        let raw = (watchURL?.isEmpty == false ? watchURL : embedURL) ?? embedURL
        return RichLink.resolved(raw)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            InlineEmbedWebView(embedURL: embedURL)
                .aspectRatio(aspectRatio, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 12,
                                            style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 0.6)
                )
            if let target = resolvedWatchURL {
                bottomBar(target: target)
            }
        }
    }

    private func bottomBar(target: URL) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: 12))
                .foregroundColor(Color.secondary)
            Text(title.isEmpty ? "嵌入视频" : title)
                .font(.caption)
                .foregroundColor(Color.secondary)
                .lineLimit(1)
            Spacer()
            Button {
                if let onOpenLink {
                    onOpenLink(target)
                } else {
                    ExternalLinkOpener.open(target)
                }
            } label: {
                HStack(spacing: 3) {
                    Text("打开原视频")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.tint)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 4)
    }
}

private struct InlineEmbedWebView: UIViewRepresentable {
    let embedURL: String

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var loadedURL = ""

        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            // 播放器内部点击跳转（点 B 站标题/Logo）转交
            // 外部打开，不白屏吞掉。
            if let url = navigationAction.request.url {
                Task { @MainActor in ExternalLinkOpener.open(url) }
            }
            return nil
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // 仅拦截用户点击导致的主框架外跳；iframe 内部
            // 加载全部放行。
            if navigationAction.navigationType == .linkActivated,
               navigationAction.targetFrame?.isMainFrame == true,
               let url = navigationAction.request.url {
                Task { @MainActor in ExternalLinkOpener.open(url) }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = [.all]
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = true
        wv.backgroundColor = .black
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        guard context.coordinator.loadedURL != embedURL else { return }
        context.coordinator.loadedURL = embedURL
        let escaped = embedURL
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        let html = """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <style>html,body{margin:0;padding:0;width:100%;height:100%;background:#000;overflow:hidden;}iframe{width:100%;height:100%;border:0;display:block;}</style>
        </head><body>
        <iframe src="\(escaped)" frameborder="0" scrolling="no" allowfullscreen="true" allow="fullscreen; picture-in-picture" referrerpolicy="no-referrer-when-downgrade"></iframe>
        </body></html>
        """
        wv.loadHTMLString(html, baseURL: URL(string: NSConfig.base + "/"))
    }

    static func dismantleUIView(_ wv: WKWebView, coordinator: Coordinator) {
        // 离屏/切页拆除时停播释放，避免滑走后仍出声。
        wv.stopLoading()
        wv.loadHTMLString("", baseURL: nil)
    }
}

// MARK: - 帖子内嵌投票卡片（nsapp://vote?id=N，1.6）

/// 支持单选/多选提交、已投/锁定结果进度条展示与失败重试。
/// 未投票前服务端不下发 count，不伪造 0 票；提交失败显示
/// 真实错误不假成功，成功后重新拉取票数。
struct VoteCardView: View {
    let voteID: Int
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @State private var info: VoteInfo?
    @State private var loading = true
    @State private var errorMsg: String?
    @State private var selectedIDs: Set<Int> = []
    @State private var submitting = false
    @State private var submitError: String?
    @State private var retryTick = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let info {
                loadedCard(info)
            } else if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载投票 #\(voteID)…")
                        .font(settings.font(14))
                        .foregroundColor(Color.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 14)
            } else {
                VStack(spacing: 8) {
                    Text(errorMsg ?? "投票加载失败")
                        .font(settings.font(13))
                        .foregroundColor(Color.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") { retryTick += 1 }
                        .font(settings.font(13, weight: .semibold))
                        .foregroundColor(settings.accent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        // 切号后投票状态因账号而异，task id 带 currentID 自动重拉。
        .task(id: "\(voteID)-\(retryTick)-\(session.currentID)") {
            await loadVote()
        }
    }

    @ViewBuilder
    private func loadedCard(_ info: VoteInfo) -> some View {
        let canVote = !info.hasVoted && !info.locked
        let showResults = info.hasVoted || info.locked || info.totalCount != nil
        header(info)
        VStack(spacing: 8) {
            ForEach(info.items) { item in
                if canVote {
                    selectableRow(item: item, multiple: info.multiple)
                } else {
                    resultRow(item: item, total: showResults ? info.totalCount : nil)
                }
            }
        }
        if let submitError {
            Text(submitError)
                .font(settings.font(12.5))
                .foregroundColor(Color.red)
        }
        if canVote {
            submitButton
        }
        footer(info)
    }

    private func header(_ info: VoteInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(info.title)
                    .font(settings.font(16, weight: .semibold))
                    .foregroundColor(Color.primary)
                Spacer(minLength: 4)
                Text(info.multiple ? "可多选" : "单选")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(settings.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(settings.accent.opacity(0.12))
                    .cornerRadius(5)
                if info.locked {
                    Text("已锁定")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12))
                        .cornerRadius(5)
                }
            }
            Divider()
        }
    }

    private func selectableRow(item: VoteOption, multiple: Bool) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        return Button {
            if multiple {
                if isSelected { _ = selectedIDs.remove(item.id) }
                else { _ = selectedIDs.insert(item.id) }
            } else {
                selectedIDs = [item.id]
            }
            submitError = nil
        } label: {
            HStack(spacing: 10) {
                Image(systemName: multiple
                      ? (isSelected ? "checkmark.square.fill" : "square")
                      : (isSelected ? "largecircle.fill.circle" : "circle"))
                    .font(.system(size: 18))
                    .foregroundColor(isSelected ? settings.accent : Color.secondary)
                Text(item.text)
                    .font(settings.font(15))
                    .foregroundColor(Color.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .background(isSelected ? settings.accent.opacity(0.08)
                                   : Color(.systemBackground).opacity(0.7))
            .cornerRadius(10)
        }
        .buttonStyle(.plain)
        .disabled(submitting)
    }

    private var submitButton: some View {
        Button {
            Task { await submit() }
        } label: {
            HStack(spacing: 6) {
                if submitting { ProgressView().controlSize(.small).tint(Color.white) }
                Text(submitting ? "提交中…" : "提交投票")
                    .font(settings.font(14, weight: .semibold))
            }
            .foregroundColor(Color.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(selectedIDs.isEmpty || submitting
                        ? Color.secondary.opacity(0.35) : settings.accent)
            .cornerRadius(10)
        }
        .buttonStyle(.plain)
        .disabled(selectedIDs.isEmpty || submitting)
    }

    private func footer(_ info: VoteInfo) -> some View {
        HStack {
            Text(verbatim: "nsapp://vote?id=\(info.id)（\(info.isPublic ? "公开投票" : "匿名投票")）")
            Spacer()
            if let total = info.totalCount {
                Text(verbatim: "共 \(total) 票")
            }
        }
        .font(.system(size: 11.5))
        .foregroundColor(Color.secondary)
    }

    private func resultRow(item: VoteOption, total: Int?) -> some View {
        let ratio: Double = {
            guard let c = item.count, let t = total, t > 0 else { return 0 }
            return min(1, max(0, Double(c) / Double(t)))
        }()
        return ZStack(alignment: .leading) {
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill((item.voted ? settings.accent : Color.secondary).opacity(0.14))
                    .frame(width: geo.size.width * ratio)
            }
            HStack(spacing: 8) {
                if item.voted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(settings.accent)
                }
                Text(item.text)
                    .font(settings.font(14.5, weight: item.voted ? .semibold : .regular))
                    .foregroundColor(Color.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if let c = item.count {
                    let pct = (total ?? 0) > 0 ? Int((ratio * 100).rounded()) : 0
                    Text(verbatim: "\(c) 票 (\(pct)%)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(item.voted ? settings.accent : Color.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
        }
        .background(Color(.systemBackground).opacity(0.7))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func loadVote() async {
        loading = true
        errorMsg = nil
        selectedIDs.removeAll()
        submitError = nil
        do {
            let fresh = try await ActionRepository().voteInfo(id: voteID)
            guard !Task.isCancelled else { return }
            info = fresh
        } catch {
            guard !Task.isCancelled else { return }
            errorMsg = error.localizedDescription
        }
        loading = false
    }

    private func submit() async {
        guard session.isLoggedIn else {
            submitError = "请先登录后再投票"
            return
        }
        guard !selectedIDs.isEmpty, !submitting else { return }
        submitting = true
        submitError = nil
        defer { submitting = false }
        do {
            try await ActionRepository().submitVote(itemIDs: selectedIDs.sorted())
            selectedIDs.removeAll()
            info = try await ActionRepository().voteInfo(id: voteID)
        } catch {
            submitError = error.localizedDescription
        }
    }
}

// MARK: - NodeSeek 魔法标签页（nsk-magic-tabs）
// sry 2026-12-12 发的修改说明文档第一部分：胶囊标签切换，页内块
// 走同一 BlocksView（图片/@/内链行为与正文一致，settings 环境
// 对象由外层继承）。
private struct MagicTabsView: View {
    let tabs: [ContentTab]
    var onMention: ((Int, String) -> Void)?
    var onPost: ((Int) -> Void)?
    @State private var selected = 0
    @Environment(\.colorScheme) private var scheme

    /// 标签缩减后 selected 可能越界，展示与取页一律钳制。
    private var clampedSelected: Int {
        min(max(selected, 0), max(tabs.count - 1, 0))
    }

    /// 递归提取块集合内全部图片 URL（图片块、嵌套 tabs，
    /// 以及折叠/Callout/表格/段落文本里的 Markdown 图片）。
    private static func collectImageURLs(in blocks: [ContentBlock]) -> [String] {
        var urls: [String] = []
        for b in blocks {
            if case .image = b.kind, let u = b.imageURL, !u.isEmpty {
                urls.append(u)
            }
            if case .tabs(let subTabs) = b.kind {
                for t in subTabs { urls.append(contentsOf: collectImageURLs(in: t.blocks)) }
            }
            if !b.text.isEmpty, b.text.contains("![") {
                let pattern = #"!\[[^\]]*\]\(([^)\s]+)"#
                if let re = try? NSRegularExpression(pattern: pattern) {
                    let ns = b.text as NSString
                    for m in re.matches(in: b.text, range: NSRange(location: 0, length: ns.length)) {
                        if m.numberOfRanges > 1 {
                            urls.append(ns.substring(with: m.range(at: 1)))
                        }
                    }
                }
            }
        }
        return urls
    }

    /// 预加载键：全部 Tab 图片集合变化时重新触发。
    private var preloadKey: String {
        tabs.flatMap { Self.collectImageURLs(in: $0.blocks) }.joined(separator: "|")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(tabs.indices, id: \.self) { i in
                        let active = i == clampedSelected
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) { selected = i }
                        } label: {
                            Text(tabs[i].title)
                                .font(.system(size: 13.5, weight: active ? .semibold : .regular))
                                .foregroundColor(active ? (scheme == .dark ? .black : .white) : .primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(active ? Color.primary : Color.secondary.opacity(0.10))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if tabs.indices.contains(clampedSelected) {
                BlocksView(blocks: tabs[clampedSelected].blocks,
                           onMention: onMention, onPost: onPost)
                    .id(clampedSelected)
            }
        }
        .task(id: preloadKey) {
            // 打开帖子即后台预加载未选中 Tab 的全部图片
            // （当前 Tab 由视图自身优先加载），切 Tab 首帧
            // 命中内存缓存秒出图（1.5 Tabs 预加载文档）。
            // 内存缓存有 64MB 上限自动淘汰，不爆内存。
            var urls: [String] = []
            for (idx, tab) in tabs.enumerated() where idx != clampedSelected {
                urls.append(contentsOf: Self.collectImageURLs(in: tab.blocks))
            }
            guard !urls.isEmpty else { return }
            await ImageLoader.shared.prefetchImages(urls, maxPixel: 2400)
        }
        .onChange(of: tabs.count) { _, count in
            if selected >= count { selected = max(0, count - 1) }
        }
    }
}

// MARK: - ANSI 彩色终端渲染（language-ansi）
// 暗色终端框：统一 11.5pt 永不折行，默认「适应」按实测宽高
// 等比例缩放看全行（Color.clear 占位+overlay 隔离布局，
// 首帧不撑宽整页），右上角切「放大」1:1 横向滚动。
// ESC 序列由 ANSIParser 转 AttributedString，
// 不再残留 [36m/[0m 裸文本。
private struct ANSITerminalView: View {
    let raw: String
    @State private var fitWidth = true
    @State private var boxWidth: CGFloat = UIScreen.main.bounds.width - 32
    @State private var naturalSize: CGSize = .zero

    private static let baseFontSize: CGFloat = 11.5

    /// 按实测未折行总宽度严格等比例缩放到容器可用宽度内
    private var fitScale: CGFloat {
        let usable = max(boxWidth - 20, 180)
        guard naturalSize.width > 0 else { return 1 }
        return min(1, usable / naturalSize.width)
    }

    private func updateNaturalSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        if abs(naturalSize.width - size.width) > 0.5 || abs(naturalSize.height - size.height) > 0.5 {
            naturalSize = size
        }
    }

    var body: some View {
        let attributed = ANSIParser.attributed(raw, fontSize: Self.baseFontSize)
        ZStack(alignment: .topTrailing) {
            Group {
                if fitWidth {
                    let scale = fitScale
                    let scaledH: CGFloat = naturalSize.height > 0 ? naturalSize.height * scale : 120
                    // 主布局流仅放受父级约束的 Color.clear，绝不会把帖子整页撑宽；
                    // 未折行文本放在 overlay 中测宽高并按 topLeading 等比缩放。
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: scaledH)
                        .overlay(alignment: .topLeading) {
                            Text(attributed)
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: true)
                                .background(
                                    GeometryReader { g in
                                        Color.clear
                                            .onAppear { updateNaturalSize(g.size) }
                                            .onChange(of: g.size) { _, s in updateNaturalSize(s) }
                                    }
                                )
                                .scaleEffect(scale, anchor: .topLeading)
                                .opacity(naturalSize.width > 0 ? 1 : 0)
                        }
                        .padding(10)
                        .clipped()
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(attributed)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(10)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(red: 0.09, green: 0.10, blue: 0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { if g.size.width > 0 { boxWidth = g.size.width } }
                        .onChange(of: g.size.width) { _, w in if w > 0 { boxWidth = w } }
                }
            )

            Button {
                withAnimation(.easeInOut(duration: 0.2)) { fitWidth.toggle() }
            } label: {
                Text(fitWidth ? "放大" : "适应")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.88))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.45))
                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(8)
        }
        .onChange(of: raw) { _, _ in
            naturalSize = .zero
        }
    }
}
private enum ANSIParser {
    private static let defaultFG = Color(red: 0.88, green: 0.90, blue: 0.93)
    private static let regex = try? NSRegularExpression(pattern: "\u{1B}\\[([0-9;]*)m")

    // 解析结果缓存：body 每次重算不再同步编译正则/重解析全文。
    // 键 = raw + 量化字号，NSCache 自动淘汰，上限 24 条。
    private final class AttributedBox {
        let value: AttributedString
        init(_ v: AttributedString) { value = v }
    }
    private static let attributedCache: NSCache<NSString, AttributedBox> = {
        let c = NSCache<NSString, AttributedBox>()
        c.countLimit = 24
        return c
    }()
    private static let columnsCache: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 24
        return c
    }()

    static func strip(_ input: String) -> String {
        input.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    static func maxColumns(_ input: String) -> Int {
        let key = input as NSString
        if let cached = columnsCache.object(forKey: key) { return cached.intValue }
        var maxCols = 40
        for line in strip(input).split(separator: "\n", omittingEmptySubsequences: false) {
            var cols = 0
            for scalar in line.unicodeScalars {
                cols += scalar.value > 0x2E7F ? 2 : 1
            }
            if cols > maxCols { maxCols = cols }
        }
        columnsCache.setObject(NSNumber(value: maxCols), forKey: key)
        return maxCols
    }

    static func attributed(_ input: String, fontSize: CGFloat) -> AttributedString {
        let quantized = (fontSize * 10).rounded() / 10
        let key = "\(quantized)\u{1}\(input)" as NSString
        if let cached = attributedCache.object(forKey: key) { return cached.value }
        let result = parse(input, fontSize: quantized)
        attributedCache.setObject(AttributedBox(result), forKey: key)
        return result
    }

    private static func parse(_ input: String, fontSize: CGFloat) -> AttributedString {
        let cleaned = input.replacingOccurrences(of: "\r", with: "")
        var result = AttributedString()
        var fg: Color = defaultFG
        var bg: Color? = nil
        var bold = false
        var italic = false
        var underline = false

        func appendSegment(_ s: String) {
            guard !s.isEmpty else { return }
            var seg = AttributedString(s)
            var font = Font.system(size: fontSize, weight: bold ? .bold : .regular, design: .monospaced)
            if italic { font = font.italic() }
            seg.font = font
            seg.foregroundColor = fg
            if let bg { seg.backgroundColor = bg }
            if underline { seg.underlineStyle = .single }
            result.append(seg)
        }

        let ns = cleaned as NSString
        guard let regex else {
            appendSegment(cleaned)
            return result
        }
        let matches = regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                appendSegment(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            }
            let rawCodes = ns.substring(with: m.range(at: 1))
            let codes = rawCodes.isEmpty ? [0] : rawCodes.split(separator: ";").compactMap { Int($0) }
            var idx = 0
            while idx < codes.count {
                let c = codes[idx]
                switch c {
                case 0:
                    fg = defaultFG; bg = nil; bold = false; italic = false; underline = false
                case 1: bold = true
                case 3: italic = true
                case 4: underline = true
                case 22: bold = false
                case 23: italic = false
                case 24: underline = false
                case 30...37: fg = ansiColor(c - 30, bright: false)
                case 39: fg = defaultFG
                case 40...47: bg = ansiBGColor(c - 40, bright: false)
                case 49: bg = nil
                case 90...97: fg = ansiColor(c - 90, bright: true)
                case 100...107: bg = ansiBGColor(c - 100, bright: true)
                case 38 where idx + 2 < codes.count && codes[idx + 1] == 5:
                    fg = color256(codes[idx + 2]); idx += 2
                case 48 where idx + 2 < codes.count && codes[idx + 1] == 5:
                    bg = color256(codes[idx + 2]); idx += 2
                case 38 where idx + 4 < codes.count && codes[idx + 1] == 2:
                    fg = Color(red: Double(codes[idx + 2]) / 255, green: Double(codes[idx + 3]) / 255, blue: Double(codes[idx + 4]) / 255)
                    idx += 4
                case 48 where idx + 4 < codes.count && codes[idx + 1] == 2:
                    bg = Color(red: Double(codes[idx + 2]) / 255, green: Double(codes[idx + 3]) / 255, blue: Double(codes[idx + 4]) / 255)
                    idx += 4
                default: break
                }
                idx += 1
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            appendSegment(ns.substring(from: cursor))
        }
        return result
    }

    private static func ansiColor(_ code: Int, bright: Bool) -> Color {
        switch (code, bright) {
        case (0, false): return Color(red: 0.12, green: 0.14, blue: 0.16)
        case (0, true):  return Color(red: 0.50, green: 0.54, blue: 0.60)
        case (1, _):     return Color(red: 0.94, green: 0.42, blue: 0.42)
        case (2, _):     return Color(red: 0.46, green: 0.82, blue: 0.46)
        case (3, _):     return Color(red: 0.94, green: 0.80, blue: 0.36)
        case (4, _):     return Color(red: 0.42, green: 0.68, blue: 0.96)
        case (5, _):     return Color(red: 0.82, green: 0.52, blue: 0.92)
        case (6, _):     return Color(red: 0.36, green: 0.80, blue: 0.88)
        default:         return Color(red: 0.94, green: 0.96, blue: 0.98)
        }
    }

    private static func ansiBGColor(_ code: Int, bright: Bool) -> Color {
        switch (code, bright) {
        case (0, _): return Color(red: 0.16, green: 0.18, blue: 0.21)
        case (1, _): return Color(red: 0.72, green: 0.28, blue: 0.28)
        case (2, _): return Color(red: 0.36, green: 0.62, blue: 0.28)
        case (3, _): return Color(red: 0.68, green: 0.56, blue: 0.22)
        case (4, _): return Color(red: 0.22, green: 0.44, blue: 0.72)
        case (5, _): return Color(red: 0.56, green: 0.32, blue: 0.66)
        case (6, _): return Color(red: 0.22, green: 0.58, blue: 0.66)
        default:     return Color(red: 0.85, green: 0.87, blue: 0.90)
        }
    }

    private static func color256(_ n: Int) -> Color {
        if n < 8 { return ansiColor(n, bright: false) }
        if n < 16 { return ansiColor(n - 8, bright: true) }
        if n < 232 {
            let v = n - 16
            return Color(red: Double(v / 36) / 5.0, green: Double((v % 36) / 6) / 5.0, blue: Double(v % 6) / 5.0)
        }
        let gray = Double((n - 232) * 10 + 8) / 255.0
        return Color(red: gray, green: gray, blue: gray)
    }
}

// MARK: - 站内链接拦截 + 富文本（@提及/签名/介绍共用）
//
// 1.1.1 换机制：上一版 @ 只挂 seekly:// 自定义链接并靠详情根
// navigationDestination(item:) 推送，真机点不动。问题叠了两层：
// 正文/签名里的原生站内链接（/space/{uid}、/post-{id}）没被拦截、
// 落到系统打开相对 URL 静默失败；且详情栈里每行头像/用户名各自注册
// navigationDestination(isPresented:)，与 item 目的地同栈冲突不可靠。
// 现在：所有站内链接形态统一在 openURL 拦截进回调，目的地由详情/
// 主页根视图 navigationDestination(item:) 正常推入（照 Seekly 视频
// 右滑进主页、左滑返回）；目标类型与行内 isPresented 目的地不同，
// 同栈注册不冲突。
enum RichLink {
    /// 相对链接先对站点根解析（照 NS Connect PostDetailLinkResolver
    /// .destination 第一步 URL(string:relativeTo:baseURL)），
    /// /space/{uid}、space/{name}、post-{id}、//www.nodeseek.com/…
    /// 统一成绝对 URL 再判定，不靠字符串前缀猜形态。
    /// 规范化任意链接字符串：补全 // 协议、处理含中文/空格的
    /// 未编码 URL、识别漏写 https:// 的外站域名（避免误拼到
    /// nodeseek.com 域名下进站内 WebView 白屏）。
    static func normalizedURL(from raw: String) -> URL? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("//") {
            t = "https:" + t
        } else if !t.contains("://"), !t.hasPrefix("/"), !t.hasPrefix("#"),
                  !t.hasPrefix("mailto:"), !t.hasPrefix("tel:") {
            let firstSeg = t.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            let lowerFirst = firstSeg.lowercased()
            let isNSRelative = lowerFirst.hasPrefix("post-")
                || lowerFirst == "space" || lowerFirst == "member"
                || lowerFirst == "jump" || lowerFirst == "lucky"
            if !isNSRelative, firstSeg.contains("."), !firstSeg.hasPrefix(".") {
                t = "https://" + t
            }
        }
        if let u = URL(string: t), u.scheme != nil {
            return u
        }
        // 已含 %XX 时避免二次编码：先解码再按合法字符集统一编码
        // （中文文件名/空格在此补编码，Safari 才打得开）。
        let decoded = t.removingPercentEncoding ?? t
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: "#[]@!$&'()*+,;=:/?")
        if let encoded = decoded.addingPercentEncoding(withAllowedCharacters: allowed),
           let u = URL(string: encoded), u.scheme != nil {
            return u
        }
        return URL(string: t, relativeTo: URL(string: NSConfig.base + "/"))?.absoluteURL
    }
    static func resolved(_ link: String) -> URL? {
        normalizedURL(from: link)
    }
    /// 照 NS Connect NodeSeekSite.isNodeSeekHost：本域或子域，
    /// 不认 evilnodeseek.com 这类后缀冒充。
    static func isInternalHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "nodeseek.com" || host.hasSuffix(".nodeseek.com")
    }
    /// 返回非 nil 表示已处理；nil 表示真外链，交系统浏览器。
    /// 判定顺序照 NS Connect PostDetailLinkResolver.destination：
    /// 解析相对地址 → /jump 跳转 → /member?t=名字 → /space/…
    /// 用户主页 → /post-{id} 站内帖子 → 其余站内路径内嵌网页
    /// → 外站浏览器。用户链接一律原生主页（uid 形态直推，
    /// 名字形态 uid=0 推入后由主页解析），绝不进 WebView。
    @MainActor
    static func handle(_ url: URL,
                       onMention: ((Int, String) -> Void)?,
                       onPost: ((Int) -> Void)?,
                       onPostFloor: ((Int, Int?) -> Void)? = nil,
                       onInternalWeb: ((URL) -> Void)? = nil) -> OpenURLAction.Result? {
        if url.scheme == "seekly" {
            let seg = url.pathComponents.dropFirst().first
                .map { $0.removingPercentEncoding ?? $0 } ?? ""
            // 无对应回调时不返回 handled，不吞点击。
            if url.host == "user", let uid = Int(seg), uid > 0 {
                guard let onMention else { return nil }
                let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "name" }?.value ?? ""
                onMention(uid, q)
            } else if url.host == "mention", !seg.isEmpty {
                guard let onMention else { return nil }
                onMention(0, seg)
            } else if url.host == "post", let pid = Int(seg), pid > 0 {
                guard let onPost else { return nil }
                onPost(pid)
            } else {
                return nil
            }
            return .handled
        }
        guard let resolved = normalizedURL(from: url.relativeString)
        else { return nil }
        guard isInternalHost(resolved) else { return nil }
        let path = resolved.path
        let comps = path.split(separator: "/").map(String.init)
        // /jump?to= 是站内 redirector，目标是外站：解析 to 直接开
        // 目标（NS Connect decodedHTTPRedirectTarget），不进原生页。
        if path == "/jump" {
            let to = URLComponents(url: resolved, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "to" }?.value
            if let to, let target = normalizedURL(from: to),
               let scheme = target.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                ExternalLinkOpener.open(target)
            } else {
                ExternalLinkOpener.open(resolved)
            }
            return .handled
        }
        // /member?t=用户名（NS Connect memberName 分支）：按名进
        // 原生主页。旧代码不认此形态，落到内嵌 WebView 打开网页。
        if path == "/member",
           let name = URLComponents(url: resolved, resolvingAgainstBaseURL: false)?
               .queryItems?.first { $0.name == "t" }?.value?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            guard let onMention else { return nil }
            onMention(0, name)
            return .handled
        }
        // /space/{uid} 与 /space/{name}（NS Connect isUserProfilePath
        // 只认两段路径；query/fragment 不进名字）。
        if comps.count == 2, comps[0] == "space" {
            let seg = comps[1].removingPercentEncoding ?? comps[1]
            if let uid = Int(seg), uid > 0 {
                guard let onMention else { return nil }
                onMention(uid, "")
            } else if !seg.isEmpty {
                guard let onMention else { return nil }
                onMention(0, seg)
            } else {
                return nil
            }
            return .handled
        }
        // /post-{id}(-{页})?(#楼层)? 站内帖子与评论进内部详情
        // （NS Connect NodeSeekPostRouteResolver 的
        // ^/post-(\d+)(-(\d+))?/?$；系统通知评论链接带 #楼层，
        // 有 onPostFloor 时解析 fragment 传入详情定位高亮）。
        if comps.count == 1, comps[0].hasPrefix("post-") {
            let parts = comps[0].dropFirst(5).split(separator: "-")
            if let first = parts.first, let pid = Int(first), pid > 0,
               parts.count <= 2 {
                let floor = resolved.fragment.flatMap { Int($0) }
                    .flatMap { $0 > 0 ? $0 : nil }
                if let onPostFloor {
                    onPostFloor(pid, floor)
                    return .handled
                }
                guard let onPost else { return nil }
                onPost(pid)
                return .handled
            }
        }
        // 其余站内路径：app 内已登录 WebView；无回调时不吞点击，
        // 返回 nil 交调用方处理。
        guard let onInternalWeb else { return nil }
        onInternalWeb(resolved)
        return .handled
    }
}

enum RichTextStyle {
    private enum InlineTagStyle { case underline, mark }

    // 正则只编译一次（原每次 attributed 调用在主线程重编译）。
    private static let underlineTagRegex = try? NSRegularExpression(
        pattern: #"<u>([^<\n]+?)</u>"#, options: [.caseInsensitive])
    private static let markTagRegex = try? NSRegularExpression(
        pattern: #"<mark>([^<\n]+?)</mark>"#, options: [.caseInsensitive])
    private static let inlineCodeRegex = try? NSRegularExpression(
        pattern: #"``[^`]*``|`[^`\n]*`"#)
    private static let bareURLRegex = try? NSRegularExpression(
        pattern: #"https?://[^\s<>\]\)"']+"#)
    private static let mentionRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._%+\-/@])@([A-Za-z0-9_\-\u4e00-\u9fff]{1,30})"#)

    private final class AttributedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    /// 富文本解析缓存（上限 300 条）：详情滑动/楼层资料回填时
    /// 可见段落不再反复跑 Markdown 解析与正则。
    private static let attributedCache: NSCache<NSString, AttributedBox> = {
        let c = NSCache<NSString, AttributedBox>()
        c.countLimit = 300
        return c
    }()

    /// 提取 <u>...</u> 与 <mark>...</mark> 纯文本并剥离标签，
    /// 记录片段在清洗后文本中的出现序号供回填定位同名片段；
    /// 反引号行内代码内的同名标签跳过不剥（代码示例不误解析）。
    private static func extractInlineHTMLTags(
        _ raw: String
    ) -> (String, [(InlineTagStyle, String, Int)]) {
        var cleaned = raw
        var spans: [(InlineTagStyle, String, Int)] = []
        let specs: [(InlineTagStyle, NSRegularExpression?)] = [
            (.underline, underlineTagRegex),
            (.mark, markTagRegex)
        ]
        for (style, regex) in specs {
            guard let re = regex else { continue }
            var loop = 0
            while loop < 50 {
                loop += 1
                let ns = cleaned as NSString
                // 行内代码区间（单/双反引号），其中标签不提取
                var codeRanges: [NSRange] = []
                if let codeRe = inlineCodeRegex {
                    codeRanges = codeRe.matches(
                        in: cleaned,
                        range: NSRange(location: 0, length: ns.length)
                    ).map { $0.range }
                }
                let matches = re.matches(
                    in: cleaned,
                    range: NSRange(location: 0, length: ns.length))
                guard let m = matches.first(where: { match in
                    !codeRanges.contains {
                        NSIntersectionRange($0, match.range).length > 0
                    }
                }), m.range(at: 1).location != NSNotFound else { break }
                let inner = ns.substring(with: m.range(at: 1))
                // 片段在清洗后文本中是第几次出现（回填同名定位）；
                // 计数前剔除行内代码区间，代码里的同名片段不占序号，
                // 与回填端跳过代码的计数口径一致。
                var beforeNS = ns.substring(to: m.range.location) as NSString
                for range in codeRanges.reversed()
                where range.location < m.range.location {
                    let clamped = NSIntersectionRange(
                        range,
                        NSRange(location: 0, length: m.range.location))
                    if clamped.length > 0 {
                        beforeNS = beforeNS.replacingCharacters(
                            in: clamped, with: "") as NSString
                    }
                }
                let before = beforeNS as String
                var occurrence = 0
                var search = before.startIndex
                while let r = before.range(of: inner, range: search..<before.endIndex) {
                    occurrence += 1
                    search = r.upperBound
                }
                spans.append((style, inner, occurrence))
                cleaned = ns.replacingCharacters(in: m.range, with: inner)
            }
        }
        return (cleaned, spans)
    }

    /// Markdown 渲染 + @标橙挂主页链接 + 已有站内链接改写为 seekly://
    /// + 裸 URL 自动成链。邮箱/行内代码/外链里的 @ 不误伤。
    static func attributed(_ text: String, mentions: [Mention] = []) -> AttributedString {
        let cacheKey: NSString
        if mentions.isEmpty {
            cacheKey = text as NSString
        } else {
            let mKey = mentions.map { "\($0.name):\($0.uid ?? 0)" }
                .joined(separator: ",")
            cacheKey = "\(text)\u{0}\(mKey)" as NSString
        }
        if let hit = attributedCache.object(forKey: cacheKey) {
            return hit.value
        }
        let result = attributedUncached(text, mentions: mentions)
        attributedCache.setObject(AttributedBox(result), forKey: cacheKey)
        return result
    }

    private static func attributedUncached(_ text: String,
                                           mentions: [Mention]) -> AttributedString {
        let (normalizedText, htmlTagSpans) = extractInlineHTMLTags(text)
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        var attr = (try? AttributedString(markdown: normalizedText, options: opts))
            ?? AttributedString(normalizedText)
        // 回填 <u> 下划线与 <mark> 浅黄高亮（避开行内代码，
        // 按出现序号定位，避免同名片段标错位置）
        for (style, snippet, occurrence) in htmlTagSpans where !snippet.isEmpty {
            var seen = 0
            var searchStart = attr.startIndex
            while searchStart < attr.endIndex,
                  let found = attr[searchStart...].range(of: snippet) {
                let isCode = attr[found].inlinePresentationIntent?
                    .contains(.code) == true
                if !isCode {
                    if seen == occurrence {
                        switch style {
                        case .underline:
                            attr[found].underlineStyle = .single
                        case .mark:
                            attr[found].backgroundColor =
                                Color.yellow.opacity(0.28)
                        }
                        break
                    }
                    seen += 1
                }
                searchStart = found.upperBound
            }
        }
        // 1) 已有链接：站内用户/帖子链接改写 seekly:// 并标橙；
        // 外链只标橙。形态全覆盖：/space/{uid}、/space/{name}、
        // space/{name}（无前导 /）、绝对 https://www.nodeseek.com/
        // space/…、/member?t=名字、/post-{id}、post-{id}。
        // 旧代码只认带前导 / 的 /space/ 与 /post-，相对形态与
        // /member 形态没被改写，点下去落到网页。
        for run in Array(attr.runs) {
            guard let link = run.link else { continue }
            let range = run.range
            attr[range].foregroundColor = .orange
            guard let resolved = RichLink.resolved(link.relativeString),
                  RichLink.isInternalHost(resolved) else { continue }
            let comps = resolved.path.split(separator: "/").map(String.init)
            if comps.count == 2, comps[0] == "space" {
                let seg = comps[1].removingPercentEncoding ?? comps[1]
                if let uid = Int(seg), uid > 0 {
                    attr[range].link = seeklyURL(
                        host: "user", seg: "\(uid)",
                        name: String(attr[range].characters)
                            .replacingOccurrences(of: "@", with: ""))
                } else if !seg.isEmpty {
                    attr[range].link = seeklyURL(host: "mention", seg: seg, name: nil)
                }
            } else if resolved.path == "/member",
                      let name = URLComponents(url: resolved,
                                               resolvingAgainstBaseURL: false)?
                          .queryItems?.first { $0.name == "t" }?.value,
                      !name.isEmpty {
                attr[range].link = seeklyURL(host: "mention", seg: name, name: nil)
            } else if comps.count == 1, comps[0].hasPrefix("post-"),
                      let first = comps[0].dropFirst(5).split(separator: "-").first,
                      let pid = Int(first), pid > 0 {
                attr[range].link = seeklyURL(host: "post", seg: "\(pid)", name: nil)
            }
        }
        let plain = String(attr.characters)
        // 受保护区间：已有链接 / 行内代码
        var protected: [Range<Int>] = []
        for run in attr.runs {
            let isCode = run.inlinePresentationIntent?.contains(.code) == true
            if run.link != nil || isCode {
                let lo = attr.characters.distance(from: attr.startIndex, to: run.range.lowerBound)
                let hi = attr.characters.distance(from: attr.startIndex, to: run.range.upperBound)
                protected.append(lo..<hi)
            }
        }
        func charRange(_ lo: Int, _ hi: Int) -> Range<AttributedString.Index> {
            attr.index(attr.startIndex, offsetByCharacters: lo)
                ..< attr.index(attr.startIndex, offsetByCharacters: hi)
        }
        // 2) 裸 URL 自动成链（签名里常见纯文本链接）
        if let re = bareURLRegex {
            let ns = plain as NSString
            for m in re.matches(in: plain, range: NSRange(location: 0, length: ns.length)) {
                var s = ns.substring(with: m.range)
                while let last = s.last, ".,;:!?。，；：！？".contains(last) { s = String(s.dropLast()) }
                guard let u = URL(string: s) else { continue }
                let lo = plain.distance(from: plain.startIndex,
                                        to: Range(m.range, in: plain)?.lowerBound ?? plain.startIndex)
                let hi = lo + s.count
                if protected.contains(where: { $0.overlaps(lo..<hi) }) { continue }
                let r = charRange(lo, hi)
                attr[r].foregroundColor = .orange
                let uComps = u.path.split(separator: "/").map(String.init)
                if RichLink.isInternalHost(u), uComps.count == 2,
                   uComps[0] == "space" {
                    let seg = uComps[1].removingPercentEncoding ?? uComps[1]
                    if let uid = Int(seg), uid > 0 {
                        attr[r].link = seeklyURL(host: "user", seg: "\(uid)", name: nil)
                    } else if !seg.isEmpty {
                        attr[r].link = seeklyURL(host: "mention", seg: seg, name: nil)
                    } else {
                        attr[r].link = u
                    }
                } else if RichLink.isInternalHost(u), u.path == "/member",
                          let name = URLComponents(url: u,
                                                   resolvingAgainstBaseURL: false)?
                              .queryItems?.first { $0.name == "t" }?.value,
                          !name.isEmpty {
                    attr[r].link = seeklyURL(host: "mention", seg: name, name: nil)
                } else if RichLink.isInternalHost(u),
                          let pid = HTMLParse.postID(from: u.path), pid > 0 {
                    attr[r].link = seeklyURL(host: "post", seg: "\(pid)", name: nil)
                } else {
                    attr[r].link = u
                }
                protected.append(lo..<hi)
            }
        }
        // 3) 纯文本 @用户名 标橙挂链接（uid 优先解析层映射，否则按名解析）
        guard plain.contains("@") else { return attr }
        let byName = Dictionary(mentions.map { ($0.name.lowercased(), $0.uid) },
                                uniquingKeysWith: { a, _ in a })
        guard let re = mentionRegex else { return attr }
        let ns = plain as NSString
        for m in re.matches(in: plain, range: NSRange(location: 0, length: ns.length)) {
            var name = ns.substring(with: m.range(at: 1))
            while name.hasSuffix("-") { name = String(name.dropLast()) }
            guard !name.isEmpty else { continue }
            let lo = plain.distance(from: plain.startIndex,
                                    to: Range(m.range, in: plain)?.lowerBound ?? plain.startIndex)
            let hi = lo + 1 + name.count
            if protected.contains(where: { $0.overlaps(lo..<hi) }) { continue }
            let r = charRange(lo, hi)
            attr[r].foregroundColor = .orange
            if let uid = byName[name.lowercased()] ?? nil {
                attr[r].link = seeklyURL(host: "user", seg: "\(uid)", name: name)
            } else {
                attr[r].link = seeklyURL(host: "mention", seg: name, name: nil)
            }
        }
        return attr
    }
    private static func seeklyURL(host: String, seg: String, name: String?) -> URL? {
        var comps = URLComponents()
        comps.scheme = "seekly"; comps.host = host
        comps.path = "/" + seg
        if let name, !name.isEmpty {
            comps.queryItems = [URLQueryItem(name: "name", value: name)]
        }
        return comps.url
    }
}

/// 签名/介绍/Readme 富文本：链接可点（站内进主页/帖子，外链浏览器），
/// @标橙可点。回调为空时站内链接补全域名交系统，不静默吞。
struct RichTextView: View {
    var text: String
    var fontSize: CGFloat = 14
    var color: Color = .primary
    var onMention: ((Int, String) -> Void)? = nil
    var onPost: ((Int) -> Void)? = nil
    @EnvironmentObject var settings: AppSettings
    @State private var webSheet: WebSheetURL?
    var body: some View {
        RichTextUIView(attr: RichTextStyle.attributed(text), size: fontSize,
                       color: color) { url in
            if RichLink.handle(url, onMention: onMention, onPost: onPost,
                               onInternalWeb: { webSheet = WebSheetURL(url: $0) }) == nil {
                ExternalLinkOpener.open(url)
            }
        }
        .sheet(item: $webSheet) { w in
            NavigationStack {
                SiteWebView(url: w.url)
                    .navigationTitle("NodeSeek").navigationBarTitleDisplayMode(.inline)
                    .navigationBarItems(trailing: Button("关闭") { webSheet = nil })
            }
        }
    }
}

struct WebSheetURL: Identifiable {
    var url: URL
    var id: String { url.absoluteString }
}

/// 富文本渲染（正文/引用/楼中楼/签名/介绍共用）：UITextView +
/// 委托拦截每一次链接点击，照 NS Connect DetailRichTextView 的
/// linkTapHandler 路线（其正文是 DTCoreText + 链接覆盖按钮 +
/// 委托回调，从不让系统打开链接）。SwiftUI Text + openURL 环境
/// 在真机上没拦住 @，落到浏览器打开网页，故换此机制：
/// 委托里 return false 阻止系统打开，站内链接走回调进主页/帖子/
/// 内嵌网页，只有真外链才交 UIApplication 打开浏览器。
struct RichTextUIView: UIViewRepresentable {
    var attr: AttributedString
    var size: CGFloat
    var weight: UIFont.Weight = .regular
    var color: Color = .primary
    /// 链接色（默认跟随主题色 settings.accent；私信自己气泡传白色保对比度）。
    var linkColor: Color? = nil
    /// 链接下划线（默认无，与既有调用一致；自己气泡白字链接开启）。
    var linkUnderline: Bool = false
    var lineSpacing: CGFloat = 0
    /// 段落对齐（表格表头传 .center，默认 .natural 兼容旧调用）。
    var alignment: NSTextAlignment = .natural
    /// 按内容收缩宽度（私信短消息气泡不拉满整行）；默认撑满，
    /// 正文/签名等旧调用零侵入。
    var shrinkToFit: Bool = false
    var onLink: (URL) -> Void
    @EnvironmentObject var settings: AppSettings

    func makeCoordinator() -> Coordinator { Coordinator(onLink: onLink) }

    func makeUIView(context: Context) -> UITextView {
        let resolvedLink = UIColor(linkColor ?? settings.accent)
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.dataDetectorTypes = []
        tv.linkTextAttributes = [.foregroundColor: resolvedLink,
                                 .underlineStyle: linkUnderline
                                     ? NSUnderlineStyle.single.rawValue : 0]
        tv.delegate = context.coordinator
        // 短链接/特殊 URL 在 ScrollView 里可能不触发 UITextView
        // 链接委托（渲染成主题色却点不动）：挂不拦截滚动与选字的
        // tap 兜底，Coordinator 内精确命中字符 + 0.35s 去重，
        // 与委托回调不会双触发。
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        tv.addGestureRecognizer(tap)
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return tv
    }
    func updateUIView(_ tv: UITextView, context: Context) {
        let resolvedLink = UIColor(linkColor ?? settings.accent)
        context.coordinator.onLink = onLink
        tv.linkTextAttributes = [.foregroundColor: resolvedLink,
                                 .underlineStyle: linkUnderline
                                     ? NSUnderlineStyle.single.rawValue : 0]
        let ns = Self.nsAttributed(attr, size: size * settings.baseFontSize / 16.0,
                                   weight: weight, design: settings.fontName,
                                   color: UIColor(color),
                                   linkColor: resolvedLink,
                                   lineSpacing: lineSpacing,
                                   alignment: alignment)
        if tv.attributedText != ns { tv.attributedText = ns }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView tv: UITextView,
                      context: Context) -> CGSize? {
        let maxW = proposal.width ?? UIScreen.main.bounds.width
        guard maxW > 0, maxW.isFinite else { return nil }
        let fit = tv.sizeThatFits(CGSize(width: maxW,
                                         height: .greatestFiniteMagnitude))
        if shrinkToFit {
            // UITextView.sizeThatFits 短文本也可能回满宽，用
            // attributedText 的 boundingRect 量真实行宽收缩。
            let textW = tv.attributedText?.boundingRect(
                with: CGSize(width: maxW, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil).width ?? fit.width
            let finalW = min(ceil(textW), maxW)
            return CGSize(width: max(finalW, 1), height: ceil(fit.height))
        }
        return CGSize(width: maxW, height: ceil(fit.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate,
                           UIGestureRecognizerDelegate {
        var onLink: (URL) -> Void
        private var lastLinkKey: String?
        private var lastLinkAt: Date = .distantPast
        init(onLink: @escaping (URL) -> Void) { self.onLink = onLink }
        /// 委托回调与 tap 兜底统一入口：同链接 0.35s 内只派发
        /// 一次，防两路同时命中弹出两个页面。
        private func triggerLink(_ url: URL) {
            let now = Date()
            let key = url.absoluteString
            if lastLinkKey == key,
               now.timeIntervalSince(lastLinkAt) < 0.35 { return }
            lastLinkKey = key
            lastLinkAt = now
            onLink(url)
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended,
                  let tv = gesture.view as? UITextView,
                  let attr = tv.attributedText, attr.length > 0 else { return }
            let pt = gesture.location(in: tv)
            // Use tight character range lookup at the exact tap point so
            // wrapped/adjacent links (e.g. username next to comment link in
            // system notifications) never cross-fire due to oversized hitboxes.
            let candidateRange: UITextRange? = tv.characterRange(at: pt) ?? {
                guard let pos = tv.closestPosition(to: pt) else { return nil }
                return tv.tokenizer.rangeEnclosingPosition(
                    pos, with: .character,
                    inDirection: UITextDirection(
                        rawValue: UITextLayoutDirection.right.rawValue))
                    ?? tv.tokenizer.rangeEnclosingPosition(
                        pos, with: .character,
                        inDirection: UITextDirection(
                            rawValue: UITextLayoutDirection.left.rawValue))
            }()
            guard let range = candidateRange else { return }
            let glyphRect = tv.firstRect(for: range).insetBy(dx: -1.5, dy: -1.5)
            guard glyphRect.contains(pt) else { return }
            let offset = tv.offset(from: tv.beginningOfDocument, to: range.start)
            guard offset >= 0, offset < attr.length else { return }
            let raw = attr.attribute(.link, at: offset, effectiveRange: nil)
            if let url = raw as? URL {
                triggerLink(url)
            } else if let str = raw as? String,
                      let url = RichLink.normalizedURL(from: str) ?? URL(string: str) {
                triggerLink(url)
            }
        }
        func textView(_ textView: UITextView, shouldInteractWith URL: URL,
                      in characterRange: NSRange,
                      interaction: UITextItemInteraction) -> Bool {
            triggerLink(URL)
            return false
        }
        @available(iOS 17.0, *)
        func textView(_ textView: UITextView,
                      primaryActionFor textItem: UITextItem,
                      defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content {
                return UIAction { [weak self] _ in self?.triggerLink(url) }
            }
            return defaultAction
        }
        // 长按链接不弹系统菜单（菜单里「打开链接」会绕过委托
        // 直接用浏览器打开网页）；照 NS Connect 覆盖按钮路线，
        // 链接只有一条去路：linkTapHandler 回调进原生路由。
        @available(iOS 17.0, *)
        func textView(_ textView: UITextView,
                      menuConfigurationFor textItem: UITextItem,
                      defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            if case .link = textItem.content { return nil }
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }
    }

    private static func uiFont(size: CGFloat, weight: UIFont.Weight,
                               design: String, bold: Bool, italic: Bool,
                               mono: Bool) -> UIFont {
        var w = weight
        if bold && w.rawValue < UIFont.Weight.semibold.rawValue { w = .bold }
        let base: UIFont
        if mono || design == "mono" {
            base = .monospacedSystemFont(ofSize: size, weight: w)
        } else {
            base = .systemFont(ofSize: size, weight: w)
        }
        var desc = base.fontDescriptor
        switch design {
        case "rounded":
            if let d = desc.withDesign(.rounded) { desc = d }
        case "serif":
            if let d = desc.withDesign(.serif) { desc = d }
        default: break
        }
        if italic, let d = desc.withSymbolicTraits(
            desc.symbolicTraits.union(.traitItalic)) { desc = d }
        return UIFont(descriptor: desc, size: size)
    }

    private static func nsAttributed(_ attr: AttributedString, size: CGFloat,
                                     weight: UIFont.Weight, design: String,
                                     color: UIColor,
                                     linkColor: UIColor,
                                     lineSpacing: CGFloat,
                                     alignment: NSTextAlignment = .natural) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        para.alignment = alignment
        for run in attr.runs {
            let text = String(attr[run.range].characters)
            if text.isEmpty { continue }
            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            let resolvedFG = (run.link != nil)
                ? linkColor
                : (run.foregroundColor.map { UIColor($0) } ?? color)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: uiFont(size: isCode ? size - 1 : size, weight: weight,
                              design: design,
                              bold: intent.contains(.stronglyEmphasized),
                              italic: intent.contains(.emphasized),
                              mono: isCode),
                .foregroundColor: resolvedFG,
                .paragraphStyle: para,
            ]
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if run.underlineStyle != nil {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let bg = run.backgroundColor {
                attrs[.backgroundColor] = UIColor(bg)
            }
            if let link = run.link { attrs[.link] = link }
            out.append(NSAttributedString(string: text, attributes: attrs))
        }
        if out.length == 0 {
            out.append(NSAttributedString(string: String(attr.characters), attributes: [
                .font: uiFont(size: size, weight: weight, design: design,
                              bold: false, italic: false, mono: false),
                .foregroundColor: color, .paragraphStyle: para]))
        }
        return out
    }
}

// MARK: - Markdown -> blocks (editor preview, NodeSeek-supported syntax only)
// Verified against NodeSeek's own Markdown compatibility test post
// (post-255160) and the tabs/details tutorial (post-661603): headings,
// bold/italic/strikethrough, quote, lists, task lists, table, divider,
// inline code, fenced code with language, image, LaTeX, callout
// (> [!NOTE] etc.), ::: details fold, :::: tabs. Highlight (==), sub/sup,
// spoiler (||), footnote were NOT confirmed on the forum, so the toolbar
// does not offer them.
enum MarkdownRender {
    static func blocks(_ md: String) -> [ContentBlock] {
        var out: [ContentBlock] = []
        let lines = md.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]; i += 1
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                var code: [String] = []
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[i]); i += 1
                }
                i += 1
                out.append(ContentBlock(kind: .code, text: code.joined(separator: "\n")))
                continue
            }
            if t.isEmpty { continue }
            if t.hasPrefix(":::"), t.contains("details") {
                let title = t.replacingOccurrences(of: ":::details", with: "")
                    .replacingOccurrences(of: "::: details", with: "")
                    .trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces) != ":::" {
                    body.append(lines[i]); i += 1
                }
                i += 1
                out.append(ContentBlock(kind: .details(title.isEmpty ? "点击展开" : title),
                                        text: body.joined(separator: "\n")))
                continue
            }
            // :::: tabs 预览与详情一致：收集全部 tab-item 成 .tabs
            // 胶囊标签（此前误包装成 .details 折叠条）。标签内递归
            // blocks，inCodeFence/nestedDepth 防内嵌 details/代码块
            // 里的 ::: 提前截断；独立 ::: details 仍走上方折叠分支。
            if isTabsStart(t) || parseTabItemTitle(t) != nil {
                var tabs: [ContentTab] = []
                let wrapped = isTabsStart(t)
                if !wrapped { i -= 1 }
                while i < lines.count {
                    let lt = lines[i].trimmingCharacters(in: .whitespaces)
                    if wrapped && lt.hasPrefix("::::") {
                        i += 1
                        break
                    }
                    if lt.isEmpty {
                        i += 1
                        continue
                    }
                    guard let rawTitle = parseTabItemTitle(lt) else {
                        if wrapped {
                            i += 1
                            continue
                        } else {
                            break
                        }
                    }
                    i += 1
                    var body: [String] = []
                    var inCodeFence = false
                    var nestedDepth = 0
                    while i < lines.count {
                        let inner = lines[i].trimmingCharacters(in: .whitespaces)
                        if inner.hasPrefix("```") {
                            inCodeFence.toggle()
                            body.append(lines[i])
                            i += 1
                            continue
                        }
                        if !inCodeFence {
                            if inner.hasPrefix("::::") || parseTabItemTitle(inner) != nil {
                                break
                            }
                            if inner == ":::" {
                                if nestedDepth > 0 {
                                    nestedDepth -= 1
                                    body.append(lines[i])
                                    i += 1
                                    continue
                                } else {
                                    i += 1
                                    break
                                }
                            }
                            if inner.hasPrefix(":::") {
                                nestedDepth += 1
                            }
                        }
                        body.append(lines[i])
                        i += 1
                    }
                    let title = rawTitle.isEmpty ? "标签 \(tabs.count + 1)" : rawTitle
                    let innerBlocks = blocks(body.joined(separator: "\n"))
                    tabs.append(ContentTab(title: title, blocks: innerBlocks))
                }
                if !tabs.isEmpty {
                    out.append(ContentBlock(kind: .tabs(tabs), text: ""))
                }
                continue
            }
            if t == ":::" || t == "::::" { continue }
            if t.hasPrefix("> [!"), let close = t.range(of: "]") {
                // > [!NOTE] / > [!NOTE]- 默认收起 / > [!NOTE]+ 默认展开
                // 可折叠 / > [!CAUTION] 自定义标题，编码与解析层一致。
                let rawType = String(t[t.index(t.startIndex, offsetBy: 4)..<close.lowerBound])
                    .uppercased()
                let after = String(t[close.upperBound...])
                var foldFlag = ""
                var titlePart = after
                if after.hasPrefix("+") || after.hasPrefix("-") {
                    foldFlag = String(after.prefix(1))
                    titlePart = String(after.dropFirst())
                }
                let customTitle = titlePart.trimmingCharacters(in: .whitespaces)
                let meta = customTitle.isEmpty ? "\(rawType)\(foldFlag)"
                    : "\(rawType)\(foldFlag)|\(customTitle)"
                var body: [String] = []
                while i < lines.count {
                    let lt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard lt.hasPrefix(">") else { break }
                    body.append(String(lt.dropFirst()).trimmingCharacters(in: .whitespaces)); i += 1
                }
                out.append(ContentBlock(kind: .callout(meta), text: body.joined(separator: "\n")))
                continue
            }
            if t.hasPrefix("$$") {
                if t.hasSuffix("$$"), t.count > 4 {
                    out.append(ContentBlock(kind: .code, text: String(t.dropFirst(2).dropLast(2))))
                } else {
                    var body: [String] = [String(t.dropFirst(2))]
                    while i < lines.count, !lines[i].contains("$$") { body.append(lines[i]); i += 1 }
                    i += 1
                    out.append(ContentBlock(kind: .code, text: body.joined(separator: "\n")))
                }
                continue
            }
            if t.hasPrefix("###### ") { out.append(ContentBlock(kind: .heading(6), text: String(t.dropFirst(7)))) }
            else if t.hasPrefix("##### ") { out.append(ContentBlock(kind: .heading(5), text: String(t.dropFirst(6)))) }
            else if t.hasPrefix("#### ") { out.append(ContentBlock(kind: .heading(4), text: String(t.dropFirst(5)))) }
            else if t.hasPrefix("### ") { out.append(ContentBlock(kind: .heading(3), text: String(t.dropFirst(4)))) }
            else if t.hasPrefix("## ") { out.append(ContentBlock(kind: .heading(2), text: String(t.dropFirst(3)))) }
            else if t.hasPrefix("# ") { out.append(ContentBlock(kind: .heading(1), text: String(t.dropFirst(2)))) }
            else if t.hasPrefix("- [ ] ") { out.append(ContentBlock(kind: .taskItem(false), text: String(t.dropFirst(6)))) }
            else if t.hasPrefix("- [x] ") || t.hasPrefix("- [X] ") {
                out.append(ContentBlock(kind: .taskItem(true), text: String(t.dropFirst(6))))
            }
            else if t.hasPrefix(">") {
                // 嵌套引用 >> / >>>：剥全部行首 >，层级以 › 标记。
                var rest = t
                var level = 0
                while rest.hasPrefix(">") {
                    level += 1
                    rest = String(rest.dropFirst())
                    if rest.hasPrefix(" ") { rest = String(rest.dropFirst()) }
                }
                let marker = level > 1
                    ? String(repeating: "› ", count: level - 1) : ""
                out.append(ContentBlock(kind: .quote, text: marker + rest))
            }
            else if t == "---" || t == "***" { out.append(ContentBlock(kind: .divider, text: "")) }
            else if t.hasPrefix("- ") || t.hasPrefix("* ") { out.append(ContentBlock(kind: .listItem, text: "• " + String(t.dropFirst(2)))) }
            else if let m = t.range(of: #"^\d+\.\s"#, options: .regularExpression) {
                out.append(ContentBlock(kind: .listItem, text: t.replacingCharacters(in: m, with: String(t[m].dropLast(1)) + " ")))
            }
            else if t.hasPrefix("|") {
                // 表格行聚合必须在 imageURL 判断之前：并排图表格行
                // 含 ![image](url)，先判图片会丢第 2/3 张图并
                // 拆散表格（1.2 表格并排图修复）。连续表格行
                // 合并成一个完整 .table 块。
                var tableLines: [String] = [t]
                while i < lines.count {
                    let next = lines[i].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix("|") else { break }
                    tableLines.append(next)
                    i += 1
                }
                out.append(ContentBlock(kind: .table, text: tableLines.joined(separator: "\n")))
            }
            else if let extracted = extractImages(in: t), !extracted.images.isEmpty {
                if !extracted.remainingText.isEmpty {
                    out.append(ContentBlock(kind: .paragraph, text: extracted.remainingText))
                }
                for item in extracted.images {
                    let low = item.imageURL.lowercased()
                    out.append(ContentBlock(kind: .image, text: "",
                                            imageURL: item.imageURL,
                                            sticker: low.contains("/sticker/")
                                                || low.contains("/emoji/"),
                                            linkURL: item.linkURL))
                }
            }
            else if t.lowercased().contains("nsapp://vote") {
                // 本地 Markdown 预览（编辑器/Readme）同样拆投票
                // 卡片，与详情一致，不显示裸标记（1.6）。
                out.append(contentsOf: voteSplitBlocks(t))
            }
            else { out.append(ContentBlock(kind: .paragraph, text: t)) }
        }
        return out
    }

    /// 把一行里的 nsapp://vote?id=N 拆成段落 + .vote 块。
    private static func voteSplitBlocks(_ t: String) -> [ContentBlock] {
        let pattern = #"(?:\[[^\]]*\]\(\s*nsapp://vote\?id=(\d+)[^)]*\)|nsapp://vote\?id=(\d+))"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return [ContentBlock(kind: .paragraph, text: t)]
        }
        let ns = t as NSString
        let matches = re.matches(in: t, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            return [ContentBlock(kind: .paragraph, text: t)]
        }
        var blocks: [ContentBlock] = []
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                let before = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !before.isEmpty {
                    blocks.append(ContentBlock(kind: .paragraph, text: before))
                }
            }
            let idRange = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
            if idRange.location != NSNotFound,
               let voteID = Int(ns.substring(with: idRange)), voteID > 0 {
                blocks.append(ContentBlock(kind: .vote(voteID),
                                           text: "nsapp://vote?id=\(voteID)"))
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                blocks.append(ContentBlock(kind: .paragraph, text: tail))
            }
        }
        return blocks
    }

    /// 本地 Markdown / 个人主页 Readme 图片提取：
    /// 按出现顺序提取单行内的全部图片（支持 [![alt](img)](link)、![alt](img)、
    /// <a href="..."><img src="..."></a> 与 <img src="...">），并清理剥离后的空容器标签。
    private static func extractImages(in line: String) -> (images: [(imageURL: String, linkURL: String?)], remainingText: String)? {
        let pattern = #"\[!\[[^\]]*\]\(([^)\s]+)\)\]\(([^)\s]+)\)|!\[[^\]]*\]\(([^)\s]+)\)|<a\b[^>]*href=["']([^"']+)["'][^>]*>\s*<img\b[^>]*src=["']([^"']+)["'][^>]*\/?>\s*</a>|<img\b[^>]*src=["']([^"']+)["'][^>]*\/?>"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = line as NSString
        let matches = re.matches(in: line, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }

        var images: [(imageURL: String, linkURL: String?)] = []
        for m in matches {
            if m.range(at: 1).location != NSNotFound {
                let img = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                let link = m.range(at: 2).location != NSNotFound
                    ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
                    : ""
                if !img.isEmpty { images.append((img, link.isEmpty ? nil : link)) }
            } else if m.range(at: 3).location != NSNotFound {
                let img = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)
                if !img.isEmpty { images.append((img, nil)) }
            } else if m.range(at: 5).location != NSNotFound {
                let link = m.range(at: 4).location != NSNotFound
                    ? ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces)
                    : ""
                let img = ns.substring(with: m.range(at: 5)).trimmingCharacters(in: .whitespaces)
                if !img.isEmpty { images.append((img, link.isEmpty ? nil : link)) }
            } else if m.range(at: 6).location != NSNotFound {
                let img = ns.substring(with: m.range(at: 6)).trimmingCharacters(in: .whitespaces)
                if !img.isEmpty { images.append((img, nil)) }
            }
        }
        guard !images.isEmpty else { return nil }

        var remaining = re.stringByReplacingMatches(
            in: line,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
        // 清理常见 HTML 图片居中包裹标签，避免仅含 HTML 卡片的行残留裸标签文字
        remaining = remaining
            .replacingOccurrences(of: #"</?(?:p|div|center|span|br)\b[^>]*>"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (images, remaining)
    }
    private static func isTabsStart(_ t: String) -> Bool {
        guard t.hasPrefix("::::") else { return false }
        let rest = t.drop(while: { $0 == ":" })
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        return rest == "tabs" || rest.hasPrefix("tabs ")
    }
    private static func parseTabItemTitle(_ t: String) -> String? {
        if t.hasPrefix("::: tab-item") {
            return String(t.dropFirst("::: tab-item".count))
                .trimmingCharacters(in: .whitespaces)
        }
        if t.hasPrefix(":::tab-item") {
            return String(t.dropFirst(":::tab-item".count))
                .trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}

/// 原生 Markdown 表格与并排图渲染器：
/// - 2~4 列纯文字表格：按内容权重自适应铺满屏宽，首列窄标签不占冗余空间，
///   所有单元格完整多行换行，不截断、不裁切末列；
/// - 2~3 列含并排图表格：等宽铺满屏宽，方便横向对比；
/// - 5 列及以上（或 4 列及以上含图）：横向滚动（显示滚动指示条）+ 按列内容算宽 + 多行完整显示。
private struct MarkdownTableBlockView: View {
    let raw: String
    var onOpenLink: ((URL) -> Void)? = nil
    @EnvironmentObject var settings: AppSettings

    private struct TableData {
        var rows: [[String]]
        var colCount: Int
        var hasImages: Bool
        /// 每列的内容视觉宽度分值（中文 1.8，ASCII 1.0），用于自适应列宽分配
        var colScores: [CGFloat]
    }

    private var parsed: TableData {
        let lines = raw.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var rows: [[String]] = []
        for line in lines {
            // 跳过 Markdown 对齐分隔行，如 | --- | :---: | --- |
            if Self.isSeparatorRow(line) { continue }
            var trimmed = line
            if trimmed.hasPrefix("|") { trimmed.removeFirst() }
            if trimmed.hasSuffix("|") { trimmed.removeLast() }
            let cells = trimmed.components(separatedBy: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if !cells.isEmpty { rows.append(cells) }
        }
        let colCount = rows.map(\.count).max() ?? 0
        let normalized = rows.map { row -> [String] in
            if row.count >= colCount { return row }
            return row + Array(repeating: "", count: colCount - row.count)
        }
        let hasImages = normalized.contains { row in
            row.contains { !Self.extractImageURLs(from: $0).isEmpty }
        }
        var scores = Array(repeating: CGFloat(0), count: colCount)
        for row in normalized {
            for c in 0..<colCount {
                let text = Self.stripImageMarkdown(from: row[c])
                scores[c] = max(scores[c], Self.visualLength(of: text))
            }
        }
        return TableData(rows: normalized, colCount: colCount,
                         hasImages: hasImages, colScores: scores)
    }

    /// 是否自适应铺满屏宽（无需横向滚动）
    private func shouldFitWidth(_ data: TableData) -> Bool {
        if data.hasImages { return data.colCount <= 3 }
        return data.colCount <= 4
    }

    /// 横向滚动模式下按内容计算单列宽度，避免短列过宽、长列过窄
    private func scrollColumnWidths(for data: TableData) -> [CGFloat] {
        if data.hasImages {
            return Array(repeating: 140, count: data.colCount)
        }
        return data.colScores.map { score in
            min(max(score * 9.5 + 24, 68), 156)
        }
    }

    var body: some View {
        let data = parsed
        if data.rows.isEmpty || data.colCount == 0 {
            Text(raw)
                .font(.system(size: 13, design: .monospaced))
                .padding(10)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(8)
        } else if shouldFitWidth(data) {
            fitWidthTable(data)
        } else {
            ScrollView(.horizontal, showsIndicators: true) {
                scrollableTable(data, columnWidths: scrollColumnWidths(for: data))
            }
        }
    }

    /// 铺满屏宽表格（2~4 列纯文字 / 2~3 列含图）
    @ViewBuilder
    private func fitWidthTable(_ data: TableData) -> some View {
        let minWidth: CGFloat = data.hasImages ? 80 : 52
        let extraWeights: [CGFloat] = data.hasImages
            ? Array(repeating: 1, count: data.colCount)
            : data.colScores.map { max(0, min($0, 14) - 4.0) }

        VStack(spacing: 0) {
            ForEach(Array(data.rows.enumerated()), id: \.offset) { rIdx, row in
                let isHeader = rIdx == 0 && data.rows.count > 1
                    && row.allSatisfy { Self.extractImageURLs(from: $0).isEmpty }
                TableRowLayout(minColumnWidth: minWidth, extraWeights: extraWeights) {
                    ForEach(Array(row.enumerated()), id: \.offset) { cIdx, cell in
                        cellView(cell, isHeader: isHeader, hasImages: data.hasImages,
                                 compact: data.colCount >= 4)
                            .overlay(alignment: .trailing) {
                                if cIdx < row.count - 1 {
                                    Rectangle()
                                        .fill(Color.secondary.opacity(0.18))
                                        .frame(width: 0.5)
                                }
                            }
                    }
                }
                .background(isHeader ? Color.secondary.opacity(0.1) : Color.clear)
                if rIdx < data.rows.count - 1 { Divider() }
            }
        }
        .background(Color.secondary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 0.7)
        )
    }

    /// 横向滚动表格（5 列及以上 / 4 列及以上含图）
    @ViewBuilder
    private func scrollableTable(_ data: TableData, columnWidths: [CGFloat]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(data.rows.enumerated()), id: \.offset) { rIdx, row in
                let isHeader = rIdx == 0 && data.rows.count > 1
                    && row.allSatisfy { Self.extractImageURLs(from: $0).isEmpty }
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(row.enumerated()), id: \.offset) { cIdx, cell in
                        let colW = columnWidths.indices.contains(cIdx) ? columnWidths[cIdx] : 112
                        cellView(cell, isHeader: isHeader, hasImages: data.hasImages, compact: false)
                            .frame(width: colW, alignment: isHeader ? .center : .leading)
                        if cIdx < row.count - 1 { Divider() }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(isHeader ? Color.secondary.opacity(0.1) : Color.clear)
                if rIdx < data.rows.count - 1 { Divider() }
            }
        }
        .background(Color.secondary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 0.7)
        )
    }

    @ViewBuilder
    private func cellView(_ cell: String, isHeader: Bool, hasImages: Bool,
                          compact: Bool) -> some View {
        let imgItems = Self.extractImageItems(from: cell)
        let plainText = Self.stripImageMarkdown(from: cell)
        VStack(alignment: isHeader ? .center : .leading, spacing: 6) {
            if !plainText.isEmpty {
                // 表格单元格统一走 RichTextUIView：站内 seekly:// 链接与外链
                // 均走 onOpenLink 委托与 tap 兜底，修复 SwiftUI Text 点不动问题，
                // 并保持多行完整换行与表头居中。
                RichTextUIView(
                    attr: RichTextStyle.attributed(plainText),
                    size: isHeader ? 13 : 13.5,
                    weight: isHeader ? .semibold : .regular,
                    color: isHeader ? .primary : .secondary,
                    alignment: isHeader ? .center : .natural
                ) { url in
                    if let onOpenLink {
                        onOpenLink(url)
                    } else {
                        ExternalLinkOpener.open(url)
                    }
                }
                .frame(maxWidth: .infinity,
                       alignment: isHeader ? .center : .leading)
            }
            ForEach(Array(imgItems.enumerated()), id: \.offset) { _, item in
                RemoteImageView(url: item.imageURL, maxHeight: 220,
                                allowLongImageFold: true,
                                linkURL: item.linkURL,
                                onOpenLink: onOpenLink)
            }
        }
        .padding(.horizontal, hasImages ? 6 : (compact ? 7 : 10))
        .padding(.vertical, 8)
    }

    /// 估算文本视觉宽度（CJK 计 1.8，ASCII 计 1.0）
    private static func visualLength(of text: String) -> CGFloat {
        var total: CGFloat = 0
        for scalar in text.unicodeScalars {
            total += scalar.isASCII ? 1.0 : 1.8
        }
        return total
    }

    private static func isSeparatorRow(_ line: String) -> Bool {
        let stripped = line.replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty && line.contains("-")
    }

    private struct CellImageItem {
        let imageURL: String
        let linkURL: String?
    }

    /// 单元格图片提取：[![alt](img)](link) 带链接形态优先，
    /// 普通 ![alt](img) 兜底（1.5）。
    private static func extractImageItems(from text: String) -> [CellImageItem] {
        guard let re = try? NSRegularExpression(
            pattern: #"\[!\[[^\]]*\]\(([^)\s]+)\)\]\(([^)\s]+)\)|!\[[^\]]*\]\(([^)\s]+)\)"#
        ) else {
            return []
        }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            if m.range(at: 1).location != NSNotFound {
                let img = ns.substring(with: m.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let link = m.range(at: 2).location != NSNotFound
                    ? ns.substring(with: m.range(at: 2))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                return img.isEmpty ? nil
                    : CellImageItem(imageURL: img,
                                    linkURL: link.isEmpty ? nil : link)
            }
            if m.range(at: 3).location != NSNotFound {
                let img = ns.substring(with: m.range(at: 3))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return img.isEmpty ? nil
                    : CellImageItem(imageURL: img, linkURL: nil)
            }
            return nil
        }
    }

    private static func extractImageURLs(from text: String) -> [String] {
        extractImageItems(from: text).map(\.imageURL)
    }

    private static func stripImageMarkdown(from text: String) -> String {
        text.replacingOccurrences(of: #"\[!\[[^\]]*\]\([^)]*\)\]\([^)]*\)"#,
                                  with: "", options: .regularExpression)
            .replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#,
                                  with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 自适应比例表格行布局（iOS 16+ Layout 协议）：
/// 每列先保底 minColumnWidth，剩余宽度按 extraWeights 比例分配；
/// 行高取所有单元格完整换行后的最大值，彻底避免 GeometryReader 塌陷与单行省略。
private struct TableRowLayout: Layout {
    let minColumnWidth: CGFloat
    let extraWeights: [CGFloat]

    private func columnWidths(for totalWidth: CGFloat, count: Int) -> [CGFloat] {
        guard count > 0 else { return [] }
        let baseTotal = minColumnWidth * CGFloat(count)
        if totalWidth <= baseTotal {
            return Array(repeating: totalWidth / CGFloat(count), count: count)
        }
        let remaining = totalWidth - baseTotal
        let weights = (0..<count).map { i in
            extraWeights.indices.contains(i) ? max(0, extraWeights[i]) : 0
        }
        let weightSum = weights.reduce(0, +)
        if weightSum <= 0 {
            let each = totalWidth / CGFloat(count)
            return Array(repeating: each, count: count)
        }
        return weights.map { w in
            minColumnWidth + remaining * (w / weightSum)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let count = subviews.count
        guard count > 0 else { return .zero }
        let totalWidth = proposal.width ?? 340
        let widths = columnWidths(for: totalWidth, count: count)
        var maxHeight: CGFloat = 0
        for i in 0..<count {
            let size = subviews[i].sizeThatFits(ProposedViewSize(width: widths[i], height: nil))
            maxHeight = max(maxHeight, size.height)
        }
        return CGSize(width: totalWidth, height: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = subviews.count
        guard count > 0 else { return }
        let widths = columnWidths(for: bounds.width, count: count)
        var x = bounds.minX
        for i in 0..<count {
            let w = widths[i]
            subviews[i].place(
                at: CGPoint(x: x, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: w, height: bounds.height)
            )
            x += w
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}


// MARK: - 外链统一打开器（内置 SFSafariViewController / 系统浏览器）
// 只管真外链：站内 @/帖子/主页与站内非帖子页在 RichLink.handle
// 已先行分流（原生导航 / 登录态内嵌 WebView），不会走到这里。
// 非网页协议（mailto:/tg:// 等）交系统处理，防止 Safari 崩溃。
@MainActor
enum ExternalLinkOpener {
    static func open(_ url: URL) {
        // 统一规范化：// 协议相对、缺协议域名、中文/空格未编码
        // 都补全再开，Safari/系统浏览器不再静默失败。
        let target = RichLink.normalizedURL(from: url.absoluteString) ?? url
        let scheme = target.scheme?.lowercased() ?? ""
        let isWeb = (scheme == "http" || scheme == "https")
        guard isWeb, AppSettings.shared.openLinksInAppBrowser,
              let presenter = topViewController(),
              !presenter.isBeingDismissed else {
            UIApplication.shared.open(target)
            return
        }
        let safari = SFSafariViewController(url: target)
        safari.preferredControlTintColor = UIColor(AppSettings.shared.accent)
        safari.dismissButtonStyle = .close
        safari.modalPresentationStyle = .pageSheet
        presenter.present(safari, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        let root = scenes.first?.windows.first(where: \.isKeyWindow)?.rootViewController
            ?? scenes.first?.windows.first?.rootViewController
        var top = root
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

// MARK: - 全屏图片预览与下载（支持缩放、保存相册、系统分享）
struct ImageLightboxView: View {
    let url: String
    let initialImage: UIImage?
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var saving = false
    @State private var toast: String?
    @State private var showShare = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .onTapGesture { dismiss() }

            if let img = image ?? initialImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                scale = min(max(lastScale * value, 1), 4)
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale <= 1.02 {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                        scale = 1; lastScale = 1
                                        offset = .zero; lastOffset = .zero
                                    }
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                guard scale > 1.02 else { return }
                                offset = CGSize(
                                    width: lastOffset.width + value.translation.width,
                                    height: lastOffset.height + value.translation.height
                                )
                            }
                            .onEnded { _ in
                                lastOffset = offset
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            if scale > 1.2 {
                                scale = 1; lastScale = 1
                                offset = .zero; lastOffset = .zero
                            } else {
                                scale = 2.5; lastScale = 2.5
                            }
                        }
                    }
                    .onTapGesture(count: 1) {
                        if scale <= 1.02 { dismiss() }
                    }
            } else {
                ProgressView().tint(.white)
            }

            // 顶部关闭 + 底部保存/分享操作栏
            VStack {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                Spacer()

                HStack(spacing: 14) {
                    Button {
                        Task { await saveToPhotos() }
                    } label: {
                        HStack(spacing: 6) {
                            if saving {
                                ProgressView().tint(.white).controlSize(.small)
                            } else {
                                Image(systemName: "arrow.down.to.line")
                            }
                            Text(saving ? "保存中…" : "保存图片")
                        }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.black.opacity(0.6), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.5))
                    }
                    .disabled(saving || (image ?? initialImage) == nil)

                    Button {
                        showShare = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(.black.opacity(0.6), in: Circle())
                            .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 0.5))
                    }
                    .disabled((image ?? initialImage) == nil)
                }
                .padding(.bottom, 28)
            }

            if let toast {
                Text(toast)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.78), in: Capsule())
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .sheet(isPresented: $showShare) {
            if let img = image ?? initialImage {
                ShareSheet(items: [img])
            }
        }
        .task {
            // 预览时拉取更高清大图（4096px 上限），首帧先用 initialImage 过渡不闪烁
            if let hiRes = await ImageLoader.shared.image(url: url, maxPixel: 4096) {
                image = hiRes
            }
        }
    }

    private func saveToPhotos() async {
        guard let img = image ?? initialImage else { return }
        saving = true
        defer { saving = false }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            showToast("无相册写入权限，请在系统设置中开启")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            }
            showToast("已保存到相册")
        } catch {
            showToast("保存失败：\(error.localizedDescription)")
        }
    }

    private func showToast(_ msg: String) {
        toast = msg
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toast == msg { toast = nil }
        }
    }
}

// MARK: - 帖子长按预览（Peek & Pop）
/// 首帧立即显示标题与作者信息，异步拉取主楼正文前 8 个块渲染。
struct PostLongPressPreviewView: View {
    let summary: PostSummary
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings
    @State private var detail: PostDetail?
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(detail?.title.isEmpty == false ? detail!.title : summary.title)
                    .font(settings.font(18, weight: .bold))
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    AvatarView(
                        uid: detail?.authorUID ?? summary.authorUID,
                        pageURL: detail?.avatarURL ?? summary.avatarURL,
                        size: 28,
                        name: detail?.author.isEmpty == false ? detail!.author : summary.author
                    )
                    Text(detail?.author.isEmpty == false ? detail!.author : summary.author)
                        .font(settings.font(13, weight: .semibold))
                        .foregroundColor(.primary)
                    let timeStr = detail?.timeText.isEmpty == false ? detail!.timeText : summary.timeText
                    if !timeStr.isEmpty {
                        Text("· \(timeStr)")
                            .font(settings.font(12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }

                Divider()

                if let d = detail {
                    if d.blocks.isEmpty {
                        Text("暂无正文内容")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        BlocksView(blocks: Array(d.blocks.prefix(8)))
                    }
                } else if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载帖子内容…")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
                } else if failed {
                    Text("预览加载失败，点按直接打开帖子")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                }
            }
            .padding(16)
        }
        .frame(width: 340, height: 420)
        .background(settings.resolvedTheme(dark: scheme == .dark).surfaceBackground)
        .task(id: summary.id) {
            loading = true
            failed = false
            do {
                detail = try await PostRepository().detail(id: summary.id, page: 1)
            } catch {
                failed = true
            }
            loading = false
        }
    }
}
