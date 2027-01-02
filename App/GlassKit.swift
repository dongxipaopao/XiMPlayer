import SwiftUI
import ImageIO
import CoreImage
import TVCore

extension View {
    /// `endsWhenIdle`: on iPhone and iPad, search mode ends when the page is scrolled or the keyboard goes away with nothing
    /// typed, as after Cancel. For a pushed page: in search mode the bar has no title or back button and swiping back is off.
    @ViewBuilder func catalogSearchable(text: Binding<String>, prompt: String, endsWhenIdle: Bool = false) -> some View {
        #if os(tvOS)
        // T366: never an open keyboard on a page. Only the magnifier in the title row; pressing it opens the keyboard
        // (the same entry as Sources and Live TV).
        modifier(TVSearchEntry(text: text, prompt: prompt, lift: TVSearchEntry.topRowLift, onSubmit: {}))
        #elseif os(iOS)
        if endsWhenIdle {
            modifier(IdleEndingSearch(text: text, prompt: prompt))
        } else {
            searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(prompt))
        }
        #else
        searchable(text: text, prompt: Text(prompt))
        #endif
    }
}

extension View {
    /// Apple TV opens the page on its content, with a magnifier at the top right: only pressing it opens the keyboard
    /// (the system search line sat over the keyboard row and pushed the page down). Elsewhere it is `catalogSearchable`.
    /// `onSubmit` runs when a search is submitted from the keyboard's screen, which closes first.
    @ViewBuilder func tvSearchEntry(text: Binding<String>, prompt: String, leading: AnyView? = nil, trailing: AnyView? = nil, lift: CGFloat = 0, external: Binding<Bool>? = nil, hidden: Bool = false, magnifierHidden: Bool = false, hidesOnScroll: Bool = true, inset: CGFloat? = nil, leadingPadding: CGFloat? = nil, trailingPadding: CGFloat? = nil, rowTop: CGFloat? = nil, rowOffsetY: CGFloat = 0, top: CGFloat = TVTopRowMetrics.top, onMagnifier: (() -> Void)? = nil, gate: TVMagnifierGate? = nil, onSubmit: @escaping () -> Void = {}) -> some View {
        #if os(tvOS)
        if hidden { self } else { modifier(TVSearchEntry(text: text, prompt: prompt, leading: leading, trailing: trailing, lift: lift, external: external, magnifierHidden: magnifierHidden, hidesOnScroll: hidesOnScroll, inset: inset, leadingPadding: leadingPadding, trailingPadding: trailingPadding, rowTop: rowTop, rowOffsetY: rowOffsetY, onMagnifier: onMagnifier, gate: gate, top: top, onSubmit: onSubmit)) }
        #else
        catalogSearchable(text: text, prompt: prompt)
        #endif
    }
}

#if os(iOS)
/// The system search field, whose search mode ends when the page is scrolled or the keyboard hides with the field empty.
/// Left alone, tapping the field and then scrolling kept the page in search mode until Cancel: no title, no back button,
/// no swipe back, and a page that dropped frames while scrolling (#699). Applied to the page's scroll view.
private struct IdleEndingSearch: ViewModifier {
    @Binding var text: String
    let prompt: String
    @State private var presented = false
    func body(content: Content) -> some View {
        content
            .searchable(text: $text, isPresented: $presented, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(prompt))
            .onScrollByHand { endIfIdle() }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in endIfIdle() }
    }
    private func endIfIdle() {
        if presented && text.isEmpty { presented = false }
    }
}
#endif

/// A Liquid Glass recipe. On macOS 26, iOS 26 and tvOS 26 it is real glass; on macOS 15, iOS 17–18 and tvOS 17–18,
/// which have no glass, `glassSurface` draws a material with the same tint instead.
struct GlassStyle {
    var tint: Color?
    var isInteractive = false
    var isVisible = true
    static let regular = GlassStyle()
    static let identity = GlassStyle(isVisible: false)
    func tint(_ color: Color) -> GlassStyle { var style = self; style.tint = color; return style }
    func interactive() -> GlassStyle { var style = self; style.isInteractive = true; return style }
    @available(macOS 26, iOS 26, tvOS 26, *)
    var glass: Glass {
        guard isVisible else { return .identity }
        var glass = Glass.regular
        if let tint { glass = glass.tint(tint) }
        return isInteractive ? glass.interactive() : glass
    }
}

/// `GlassEffectContainer` where it exists, so nearby glass shapes blend; a plain group before OS 26.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat?
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26, iOS 26, tvOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

#if !os(tvOS)
private struct ChromeGroupedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Inside a player's button group (`chromeGroup`): the group draws the glass, so `chromeButton()` draws none.
    var chromeGrouped: Bool {
        get { self[ChromeGroupedKey.self] }
        set { self[ChromeGroupedKey.self] = newValue }
    }
}

extension View {
    /// A row of player buttons in one glass capsule, as a toolbar groups its items. A glass circle for each button
    /// read as a string of loose bubbles.
    func chromeGroup(inset: CGFloat = 0) -> some View {
        padding(inset).glassSurface(.regular, in: Capsule()).environment(\.chromeGrouped, true)
    }
}
#endif

#if os(macOS)
/// `chromeButton()` on the Mac: the bordered glass circle alone, or a plain button in a group's capsule.
private struct MacChromeButton: ViewModifier {
    @Environment(\.chromeGrouped) private var grouped
    @ViewBuilder func body(content: Content) -> some View {
        if grouped {
            content.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .fixedSize()
                .frame(width: 34, height: 34)
                .playerBarButton()
        } else {
            content.controlButton().buttonBorderShape(.circle).appControlSize(.large)
        }
    }
}
#endif

#if os(macOS)
/// A button in the Mac player's top bar. The bar draws one glass capsule around all of them, so a button has no glass
/// of its own; a soft circle shows which one is under the pointer.
private struct PlayerBarButton: ViewModifier {
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background { Circle().fill(.white.opacity(hovering ? 0.16 : 0)) }
            .contentShape(Circle())
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

extension View {
    func playerBarButton() -> some View { modifier(PlayerBarButton()) }
}
#endif

extension View {
    /// Apple TVs without Liquid Glass on tvOS 26 take the material path too: there the glass dropped its tint, so a
    /// focused chip's white plate never showed and its black label sat on a dark capsule (#214).
    @ViewBuilder func glassSurface(_ style: GlassStyle = .regular, in shape: some Shape) -> some View {
        #if os(tvOS)
        modifier(CoverGlass(style: style, shape: shape))
        #else
        liveGlassSurface(style, in: shape)
        #endif
    }

    @ViewBuilder fileprivate func liveGlassSurface(_ style: GlassStyle, in shape: some Shape) -> some View {
        if #available(macOS 26, iOS 26, tvOS 26, *), LiquidGlassSupport.current {
            glassEffect(style.glass, in: shape)
        } else if style.isVisible {
            background {
                shape.fill(.ultraThinMaterial).overlay { if let tint = style.tint { shape.fill(tint) } }
            }
        } else {
            self
        }
    }

    #if !os(tvOS)
    /// A bar pinned to the top that content scrolls under: a soft scroll edge on OS 26, a bar material before.
    /// `hardEdge` for a tall bar, which content must not show through.
    @ViewBuilder func topBar<Bar: View>(hardEdge: Bool = false, @ViewBuilder _ bar: () -> Bar) -> some View {
        let bar = bar()
        if #available(macOS 26, iOS 26, *) {
            scrollEdgeEffectStyle(hardEdge ? .hard : .soft, for: .top).safeAreaBar(edge: .top, spacing: 0) { bar }
        } else {
            safeAreaInset(edge: .top, spacing: 0) { bar.background(.bar) }
        }
    }
    #endif

    #if os(macOS)
    /// A page whose artwork runs under the window toolbar: the toolbar draws no backing and, on macOS 26, the scroll
    /// edge is soft, so the art fades under the toolbar instead of stopping at a solid band.
    @ViewBuilder func artUnderToolbar() -> some View {
        if #available(macOS 26, *) {
            toolbarBackgroundVisibility(.hidden, for: .windowToolbar).scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
    }

    /// A page whose hero runs up to the window's top edge, as in the TV app: while the hero is under the toolbar the
    /// toolbar draws nothing over it, neither a backing nor the scroll edge's blur. Once the page scrolls past the hero
    /// the soft edge comes back, so rows don't run sharp under the toolbar's buttons.
    @ViewBuilder func heroUnderToolbar(_ underHero: Bool) -> some View {
        if #available(macOS 26, *) {
            toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .scrollEdgeEffectStyle(.soft, for: .top)
                .scrollEdgeEffectHidden(underHero, for: .top)
        } else {
            toolbarBackgroundVisibility(underHero ? .hidden : .automatic, for: .windowToolbar)
        }
    }
    #endif

    #if os(iOS)
    /// iOS 26: the tab bar shrinks to the current tab while scrolling down, unless switched off in Settings.
    @ViewBuilder func minimizesTabBarOnScroll(_ enabled: Bool) -> some View {
        if #available(iOS 26, *) { tabBarMinimizeBehavior(enabled ? .onScrollDown : .never) } else { self }
    }
    #endif

    // iOS 17 and tvOS 17 stand-ins for iOS 18 and tvOS 18 APIs. macOS 15 always takes the first branch.

    /// Calls `action` when someone starts scrolling by hand. Before iOS 18 there is no scroll phase,
    /// so a drag on the scroll view stands in.
    @ViewBuilder func onScrollByHand(_ action: @escaping () -> Void) -> some View {
        if #available(iOS 18, tvOS 18, *) {
            onScrollPhaseChange { _, phase in if phase == .interacting { action() } }
        } else {
            #if os(tvOS)
            self
            #else
            simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in action() })
            #endif
        }
    }

    /// `onScrollVisibilityChange`; before iOS 18 and tvOS 18 the visible share comes from the view's bounds
    /// against its scroll view's.
    @ViewBuilder func onScrolledIntoView(threshold: Double, _ action: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 18, tvOS 18, *) {
            onScrollVisibilityChange(threshold: threshold, action)
        } else {
            onGeometryChange(for: Bool.self) { geometry in
                let own = CGRect(origin: .zero, size: geometry.size)
                guard own.width * own.height > 0, let viewport = geometry.bounds(of: .scrollView) else { return false }
                let shown = own.intersection(viewport)
                return !shown.isNull && shown.width * shown.height >= own.width * own.height * threshold
            } action: { action($0) }
        }
    }

    #if !os(tvOS)
    /// `searchFocused`; before iOS 18 a search field can't be focused from code, so it keeps the viewer's focus.
    @ViewBuilder func searchFieldFocused(_ focused: FocusState<Bool>.Binding) -> some View {
        if #available(iOS 18, *) { searchFocused(focused) } else { self }
    }
    #endif

    /// `controlSize(_:)`, which tvOS 17 can load. SwiftUI's is `@inlinable`: a Release build inlines its key path to
    /// `EnvironmentValues.controlSize`, and the tvOS 26 and later SDKs name that property as moved to SwiftUICore
    /// (its `@_originallyDefinedIn` leaves out tvOS), a symbol only tvOS 18 and later export. dyld then stopped the
    /// app at launch on every tvOS 17 Apple TV (#634). Left unoptimized, this calls SwiftUI's exported function.
    #if os(tvOS)
    @inline(never) @_optimize(none)
    func appControlSize(_ size: ControlSize) -> some View { controlSize(size) }
    #else
    func appControlSize(_ size: ControlSize) -> some View { controlSize(size) }
    #endif

    /// The breathing symbol effect; iOS 17 and tvOS 17 have no breathe, so the symbol pulses instead.
    @ViewBuilder func breathingSymbol() -> some View {
        if #available(iOS 18, tvOS 18, *) {
            symbolEffect(.breathe, options: .repeat(.periodic(delay: 2.5)))
        } else {
            symbolEffect(.pulse, options: .repeating.speed(0.4))
        }
    }
}

extension Color {
    /// `mix(with:by:)`; before iOS 18 and tvOS 18 a plain blend in sRGB.
    func blend(with other: Color, by fraction: Double) -> Color {
        if #available(iOS 18, tvOS 18, *) { return mix(with: other, by: fraction) }
        let environment = EnvironmentValues()
        let from = resolve(in: environment), to = other.resolve(in: environment)
        // Resolved components are linear; blending gamma-encoded values looks closer to mix's perceptual default.
        func encoded(_ linear: Float) -> Double { Double(pow(max(0, linear), 1 / 2.2)) }
        func mixed(_ a: Float, _ b: Float) -> Double { encoded(a) + (encoded(b) - encoded(a)) * fraction }
        return Color(.sRGB, red: mixed(from.red, to.red), green: mixed(from.green, to.green), blue: mixed(from.blue, to.blue),
                     opacity: Double(from.opacity + (to.opacity - from.opacity) * Float(fraction)))
    }
}

// Content-first surfaces: neutral backgrounds, quiet controls, and strong selection contrast.

/// The app's colours. Classic, the default theme (App/ColorThemes.swift), has navy canvases with neutral controls: the
/// active state is light on dark (dark on light), never a hue, so it reads the same on Liquid Glass.
enum Brand {
    /// Selection, prominent actions and progress, in the colour theme's highlight. Classic's is a fixed grey rather than
    /// `.primary`: as a tint, `.primary` turned prominent buttons white-on-white. On Apple TV no button is filled with it,
    /// so it never sits beside the white focus.
    static var accent: Color { ColorThemes.shared.current.palette.accent }
    /// Label colour on an accent fill.
    static var onAccent: Color { ColorThemes.shared.current.palette.onAccent }
    /// The icon's cyan, for decoration only (icon tiles, charts, artwork placeholders), not for state. A mixed colour
    /// theme puts its own four icon colours in place of cyan, indigo, teal and amber.
    static var cyan: Color { decor(0) ?? ThemeRegions.standardDecor[0] }
    static var indigo: Color { decor(1) ?? ThemeRegions.standardDecor[1] }
    static var teal: Color { decor(2) ?? ThemeRegions.standardDecor[2] }
    static var amber: Color { decor(3) ?? ThemeRegions.standardDecor[3] }
    private static func decor(_ index: Int) -> Color? { ColorThemes.shared.current.palette.regions?.decor[index] }
    static let rose = Color(red: 0.95, green: 0.38, blue: 0.42)
    /// Yingxia's own credit. Third-party notices keep their authors' copyright lines unchanged.
    static let copyright = "© 2026 getmegaportal.com"
    static let website = URL(string: "https://www.getmegaportal.com")!
}

enum Layout {
    #if os(tvOS)
    static let gutter: CGFloat = 64, posterMin: CGFloat = 240, cardMin: CGFloat = 480, tileMin: CGFloat = 340
    static let heroTitle: CGFloat = 68, detailPoster: CGFloat = 300, episodeMin: CGFloat = 200
    #elseif os(macOS)
    static let gutter: CGFloat = 24, posterMin: CGFloat = 174, cardMin: CGFloat = 280, tileMin: CGFloat = 220
    static let heroTitle: CGFloat = 48, detailPoster: CGFloat = 210, episodeMin: CGFloat = 120
    #else
    static let gutter: CGFloat = 16, posterMin: CGFloat = 104, cardMin: CGFloat = 280, tileMin: CGFloat = 160
    static let heroTitle: CGFloat = 34, detailPoster: CGFloat = 130, episodeMin: CGFloat = 90
    #endif
    /// Poster grid gaps: three columns on a phone need tighter spacing than a TV wall.
    #if os(tvOS)
    static let gridSpacing: CGFloat = 40, gridRowSpacing: CGFloat = 48
    #elseif os(macOS)
    static let gridSpacing: CGFloat = 18, gridRowSpacing: CGFloat = 22
    #else
    static let gridSpacing: CGFloat = 10, gridRowSpacing: CGFloat = 18
    #endif
    /// Space between a page's sections, between a section header and its content, and between cards.
    /// The TV needs room for the focus lift, so a focused card never touches its neighbours.
    #if os(tvOS)
    static let sectionSpacing: CGFloat = 72, headerSpacing: CGFloat = 24, cardSpacing: CGFloat = 40
    #elseif os(macOS)
    static let sectionSpacing: CGFloat = 40, headerSpacing: CGFloat = 14, cardSpacing: CGFloat = 16
    #else
    static let sectionSpacing: CGFloat = 32, headerSpacing: CGFloat = 12, cardSpacing: CGFloat = 12
    #endif
    static var cardColumns: [GridItem] {
        [GridItem(.adaptive(minimum: cardMin), spacing: cardSpacing)]
    }
    static var posterColumns: [GridItem] {
        [GridItem(.adaptive(minimum: posterMin), spacing: gridSpacing, alignment: .top)]
    }
    #if os(tvOS)
    static let maxWidth: CGFloat = 1800
    static let settingsWidth: CGFloat = 1200
    #else
    static let maxWidth: CGFloat = 1240
    static let settingsWidth: CGFloat = 760
    #endif
}

/// Shared opaque surfaces keep content and controls legible in both appearances.
struct Backdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        // Flat canvas in the colour theme (Classic: navy / cool white); artwork supplies the rest of the colour.
        ThemeCanvas(palette: ColorThemes.shared.current.palette, dark: scheme == .dark).ignoresSafeArea()
    }
}

struct Surface: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let palette = ColorThemes.shared.current.palette
        scheme == .dark ? palette.surfaceDark : palette.surfaceLight
    }
}

extension View {
    /// Fills the screen first: applied to a bare `ContentUnavailableView` the backdrop would
    /// otherwise shrink to that view and show as a box.
    func screenBackdrop() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity).background { Backdrop() }
    }

    @ViewBuilder func screenTitle(_ title: String, width: CGFloat = Layout.maxWidth) -> some View {
        #if os(tvOS)
        navigationTitle("")
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                Text(title).font(.system(size: 38, weight: .bold))
                    .lineLimit(1)
                    .frame(maxWidth: width, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Layout.gutter).padding(.top, 16).padding(.bottom, 12)
                    .background(TVStyle.background)
            }
        #else
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        #endif
    }

    /// A tab's root page: titled on iPhone, iPad and Mac, untitled on tvOS, where the tab bar already
    /// names the page and a second title under it only repeats it.
    @ViewBuilder func tabTitle(_ title: String) -> some View {
        #if os(tvOS)
        toolbar(.hidden, for: .navigationBar)
        #else
        screenTitle(title)
        #endif
    }

    @ViewBuilder func tvFocusSection() -> some View {
        #if os(tvOS)
        focusSection()
        #else
        self
        #endif
    }

    @ViewBuilder func pageContainer() -> some View {
        #if os(tvOS)
        padding(.horizontal, Layout.gutter).padding(.vertical, 28)
            .frame(maxWidth: Layout.maxWidth).frame(maxWidth: .infinity)
        #else
        padding(Layout.gutter).frame(maxWidth: Layout.maxWidth).frame(maxWidth: .infinity)
        #endif
    }

    func glassPanel(cornerRadius: CGFloat = 16, tint: Color? = nil) -> some View {
        contentPanel(cornerRadius: min(cornerRadius, 16))
    }

    func contentPanel(cornerRadius: CGFloat = 12) -> some View {
        glassSurface(.regular, in: RoundedRectangle(cornerRadius: max(cornerRadius, 14), style: .continuous))
    }

    /// A cover with captions under it. On Apple TV it takes Discover's focus: the cover itself lifts with the
    /// system's Liquid Glass rim and parallax (the first image in the label, rounded by `shape`) while the captions
    /// stay; there is no plate around the card. Covers inside use `posterClip`, as a clip would cut the rim off.
    @ViewBuilder func cardButton(_ shape: ButtonBorderShape = .roundedRectangle(radius: 12)) -> some View {
        #if os(tvOS)
        modifier(TVCardButton(shape: shape))
        #else
        buttonStyle(LiftButtonStyle())
        #endif
    }

    /// A row of a small picture beside text: on Apple TV the whole row lifts on Liquid Glass with a light rim.
    @ViewBuilder func rowCardButton() -> some View {
        #if os(tvOS)
        buttonStyle(TVPanelStyle(cornerRadius: 16, plate: true))
        #else
        buttonStyle(LiftButtonStyle())
        #endif
    }

    /// An episode card in a horizontal row on Apple TV: the focus frame is the card itself —
    /// a thick white border and plate around picture and captions together, padding inside
    /// the layout (no negative bleed), so neighbouring cards never overlap it and the
    /// focused episode reads at a glance. Left/right moves along the row.
    @ViewBuilder func episodeCardButton() -> some View {
        #if os(tvOS)
        buttonStyle(TVEpisodeCardStyle())
        #else
        buttonStyle(LiftButtonStyle())
        #endif
    }

    /// A card made of several pictures, or with its own surface: on Apple TV the whole card lifts with a light
    /// glass rim, as Rex's large cards do, since there is no single cover for the system's lift.
    @ViewBuilder func panelCardButton(cornerRadius: CGFloat) -> some View {
        #if os(tvOS)
        buttonStyle(TVPanelStyle(cornerRadius: cornerRadius))
        #else
        buttonStyle(.plain)
        #endif
    }

    /// Rounds a cover, except inside a card button on Apple TV, whose border shape rounds it instead.
    func posterClip<S: Shape>(_ shape: S) -> some View { modifier(PosterClip(shape: shape)) }

    /// Captions under the cover of a `cardButton`: on Apple TV they move down as the cover lifts, as on Discover.
    /// `drop` is how far, as a share of the cover's height: the system grows a cover by about 40 pt along its longer
    /// side (220x330 to 246x370, 220x220 to 260x260), so a poster's bottom moves 6% of its height and a square's 9%.
    func cardCaption(drop: CGFloat = 0.06) -> some View { modifier(CardCaption(drop: drop)) }

    /// An overlay on a cover, such as a progress bar or a badge, on the view that holds its `PosterImage`. On Apple TV
    /// the image paints it into its own bitmap, so the focus lift grows, moves and tilts it with the artwork, as Rex's
    /// overlayContentView does: SwiftUI lifts only the image, never views over it, not even overlays attached to it.
    /// `animated` content (a spinner) can't be painted; it is scaled with the lift instead, which matches until the
    /// remote's touch tilts the cover.
    @ViewBuilder func coverOverlay<V: View>(alignment: Alignment = .center, animated: Bool = false,
                                            @ViewBuilder _ content: () -> V) -> some View {
        #if os(tvOS)
        if animated {
            overlay { content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment).modifier(CoverLift()) }
        } else {
            let layer = CoverOverlay(alignment: alignment, view: AnyView(content()))
            // The outer modifier runs first; inserting at the front keeps the order the overlays were written in.
            transformEnvironment(\.coverOverlays) { $0.insert(layer, at: 0) }
        }
        #else
        overlay(alignment: alignment, content: content)
        #endif
    }

    /// For cards that paint their own focus state (source cards).
    @ViewBuilder func tileButton() -> some View {
        #if os(tvOS)
        buttonStyle(TVTileStyle())
        #else
        buttonStyle(LiftButtonStyle())
        #endif
    }
}

private struct InCardButtonKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Inside a `cardButton` on Apple TV.
    var inCardButton: Bool {
        get { self[InCardButtonKey.self] }
        set { self[InCardButtonKey.self] = newValue }
    }
}

private struct CoverLiftOverrideKey: EnvironmentKey { static let defaultValue: Bool? = nil }
extension EnvironmentValues {
    /// Apple TV: when set, this wins over `isFocused` for a cover's lift and caption drop. Fast scrolling can leave a
    /// reused lazy cell's focus environment stale, so unfocused covers stayed big until focus visited and left them
    /// (user 12-06, T462); a per-item value the parent recomputes for the cell's current item cannot stick.
    var coverLiftOverride: Bool? {
        get { self[CoverLiftOverrideKey.self] }
        set { self[CoverLiftOverrideKey.self] = newValue }
    }
}

#if os(tvOS)
/// The height of the cover in a card button, which sets how far its captions move.
struct CardCoverHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct CardCoverHeightEnvironmentKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var cardCoverHeight: CGFloat {
        get { self[CardCoverHeightEnvironmentKey.self] }
        set { self[CardCoverHeightEnvironmentKey.self] = newValue }
    }
}

private struct TVCardButton: ViewModifier {
    let shape: ButtonBorderShape
    @State private var cover: CGFloat = 0
    func body(content: Content) -> some View {
        content.buttonStyle(.borderless).buttonBorderShape(shape)
            .environment(\.inCardButton, true).environment(\.cardCoverHeight, cover)
            .onPreferenceChange(CardCoverHeightKey.self) { cover = $0 }
    }
}
#endif

/// An overlay that `coverOverlay` hands down to the cover's `PosterImage`.
struct CoverOverlay {
    let alignment: Alignment
    let view: AnyView
}

private struct CoverOverlaysKey: EnvironmentKey { static var defaultValue: [CoverOverlay] { [] } }
private struct BakingCoverKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var coverOverlays: [CoverOverlay] {
        get { self[CoverOverlaysKey.self] }
        set { self[CoverOverlaysKey.self] = newValue }
    }
    /// Painting a cover's overlays into its bitmap, where glass doesn't render.
    var bakingCover: Bool {
        get { self[BakingCoverKey.self] }
        set { self[BakingCoverKey.self] = newValue }
    }
}

/// The `coverOverlay`s of a cover that isn't a `PosterImage`, which has no bitmap to paint them into: they grow with
/// the lift instead.
struct CoverOverlayStack: View {
    @Environment(\.coverOverlays) private var overlays
    var body: some View { CoverOverlayLayers(overlays: overlays).modifier(CoverLift()) }
}

fileprivate struct CoverOverlayLayers: View {
    let overlays: [CoverOverlay]
    var body: some View {
        ZStack {
            ForEach(overlays.indices, id: \.self) { index in
                overlays[index].view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: overlays[index].alignment)
            }
        }
    }
}

#if os(tvOS)
/// Glass can't be painted into a bitmap, so a badge baked into a cover gets its tint as a plain fill.
private struct CoverGlass<S: Shape>: ViewModifier {
    let style: GlassStyle
    let shape: S
    @Environment(\.bakingCover) private var baking
    @ViewBuilder func body(content: Content) -> some View {
        if baking {
            content.background { if style.isVisible { shape.fill(style.tint ?? .black.opacity(0.3)) } }
        } else {
            content.liveGlassSurface(style, in: shape)
        }
    }
}
#endif

private struct CoverLift: ViewModifier {
    #if os(tvOS)
    @Environment(\.isFocused) private var focused
    @Environment(\.inCardButton) private var inCardButton
    @Environment(\.coverLiftOverride) private var liftOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        // The system grows a focused cover by 12% about its centre (measured on the TV, as in Rex).
        let lifted = inCardButton && (liftOverride ?? focused)
        return content.scaleEffect(lifted ? 1.12 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: lifted)
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}

private struct CardCaption: ViewModifier {
    let drop: CGFloat
    #if os(tvOS)
    @Environment(\.isFocused) private var focused
    @Environment(\.cardCoverHeight) private var cover
    @Environment(\.coverLiftOverride) private var liftOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        // A share of the cover's height: 6% for posters, as Rex's captions and DiscoverTVNativeShelf.Cell's move.
        let lifted = liftOverride ?? focused
        return content.offset(y: lifted ? cover * drop : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: lifted)
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}

private struct PosterClip<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.inCardButton) private var inCardButton
    @ViewBuilder func body(content: Content) -> some View {
        if inCardButton { content } else { content.clipShape(shape) }
    }
}

/// Pointer-aware press and hover feedback for content cards.
struct LiftButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { LiftBody(configuration: configuration) }
    struct LiftBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .opacity(configuration.isPressed ? 0.72 : (hovering ? 0.88 : 1))
                .animation(.smooth(duration: 0.22), value: hovering)
                .animation(.smooth(duration: 0.15), value: configuration.isPressed)
                #if !os(tvOS)
                .onHover { hovering = $0 }
                #endif
                #if os(macOS)
                .pointerStyle(.link)
                #endif
        }
    }
}

struct IconTile: View {
    let symbol: String
    var tint: Color = Brand.cyan
    var size: CGFloat = 44
    var body: some View {
        #if os(tvOS)
        let size = max(size, 56)
        #endif
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}

struct Pill: View {
    let text: String
    var symbol: String?
    var tint: Color = .secondary
    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol) }
            Text(text).lineLimit(1)
        }
        .font(.caption.weight(.semibold)).foregroundStyle(tint)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .glassSurface(.regular.tint(tint.opacity(0.15)), in: Capsule())
    }
}

/// Multi-line notices are separate from short metadata badges.
struct StatusNotice: View {
    let text: String
    var symbol: String = "exclamationmark.triangle.fill"
    var tint: Color = Brand.amber
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassSurface(.regular.tint(tint.opacity(0.12)), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

#if !os(tvOS)
private struct FilterChipStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(selected ? Brand.onAccent : .primary)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: 44)
            .glassSurface(selected ? .regular.tint(Brand.accent).interactive() : .regular.interactive(), in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
#endif

/// Where every tvOS page's top row sits (T424): its top edge `top` points from the screen's top, which puts the row on the line of
/// the back button; the page's own content starts no higher than `contentTop`, so the row never covers a heading.
/// 50 is right for the catalog pages (Discover, a source's page, Live TV): re-measured on the user's R33 device
/// photos (T459), their rows already center on the back pill here. Music's page passes its own 59: its back pill sits
/// lower, and at 50 its row measured 9 points above the pill (R33 photo, T458).
/// Outside the tvOS block: `tvSearchEntry`'s default parameter is compiled on iOS too (T463 iOS compile).
enum TVTopRowMetrics {
    static let top: CGFloat = 50
    static let contentTop: CGFloat = 130
}

/// The deterministic magnifier gate (Dong, T600): the page hands the search entry a gate, and the button just left of
/// the magnifier calls `enter()` from its own `.onMoveCommand` on `.right`. Until then the magnifier is out of the
/// focus graph, so an Up/Down or the engine's own pick can never land on it; the focus leaving disarms it again.
/// tvOS-only in use, but declared for every platform so `tvSearchEntry`'s signature compiles everywhere.
struct TVMagnifierGate {
    let armed: Binding<Bool>
    let focus: FocusState<Bool>.Binding
    /// Right from the magnifier's left neighbor: arm it, then focus it a tick later, once the focusable change landed.
    /// MainActor-isolated (every call site is a view's onMoveCommand) so the deferred Task inherits isolation instead
    /// of sending a non-Sendable `self` across (CI exit 65 on 426d03c6).
    @MainActor func enter() {
        armed.wrappedValue = true
        Task { focus.wrappedValue = true }
    }
}

#if os(tvOS)
/// Liquid Glass filter chip: clear glass at rest, a lighter glass for the selection, and a bright
/// white glass lift on focus, as in the TV app.
private struct TVChipStyle: ButtonStyle {
    let selected: Bool
    var lift: CGFloat = 1.06
    func makeBody(configuration: Configuration) -> some View { Plate(configuration: configuration, selected: selected, lift: lift) }
    private struct Plate: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        let lift: CGFloat
        @Environment(\.isFocused) private var focused
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(focused ? Color.black : Color.white)
                .padding(.horizontal, 22).padding(.vertical, 13)
                .frame(minHeight: 58)
                .glassSurface(glass, in: Capsule())
                .opacity(enabled ? 1 : 0.4)
                .scaleEffect(configuration.isPressed ? 0.97 : focused ? lift : 1)
                .shadow(color: .black.opacity(focused ? 0.35 : 0), radius: 16, y: 10)
                .animation(.easeOut(duration: 0.18), value: focused)
                .animation(.smooth(duration: 0.2), value: selected)
        }
        private var glass: GlassStyle {
            if focused { return .regular.tint(.white.opacity(0.9)).interactive() }
            if selected { return .regular.tint(.white.opacity(0.28)).interactive() }
            return .regular.interactive()
        }
    }
}

/// A round glass button for an icon alone (the Discover magnifier): on focus it turns white with a dark glyph and grows, like
/// the chips beside it, so the focus is plain to see (T506). The old tile style only scaled it by 5%.
private struct TVRoundIconStyle: ButtonStyle {
    let side: CGFloat
    func makeBody(configuration: Configuration) -> some View { Plate(configuration: configuration, side: side) }
    private struct Plate: View {
        let configuration: ButtonStyleConfiguration
        let side: CGFloat
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(focused ? Color.black : Color.white)
                .frame(width: side, height: side)
                .glassSurface(focused ? .regular.tint(.white.opacity(0.9)).interactive() : .regular.interactive(), in: Circle())
                .scaleEffect(configuration.isPressed ? 0.97 : focused ? 1.12 : 1)
                .shadow(color: .black.opacity(focused ? 0.35 : 0), radius: 16, y: 10)
                .animation(.easeOut(duration: 0.18), value: focused)
        }
    }
}

extension View {
    /// A Liquid Glass capsule that turns white on focus, like the chips.
    func glassRoundIcon(side: CGFloat = 76) -> some View { buttonStyle(TVRoundIconStyle(side: side)) }

    /// `lift` is how much it grows on focus; 1 keeps a wide pill (the search field) its own size. `selected` gives it the
    /// chosen chip's lighter glass, for a button that stays on (倒序).
    func glassPill(lift: CGFloat = 1.06, selected: Bool = false) -> some View { buttonStyle(TVChipStyle(selected: selected, lift: lift)) }
}

/// The query as a glass pill after a magnifying glass, as in the TV app's search. The remote's
/// keyboard has no return key, so this is what runs a typed search.
struct SearchQueryButton: View {
    let query: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Label(query, systemImage: "magnifyingglass").lineLimit(1) }
            .glassPill()
            .accessibilityLabel(L10n.text("Search %@", query))
    }
}

/// Puts `row` in the top row's place. The page's own top inset is read first (it is 135 points on one page and 110 on
/// another), so the row is placed from the screen's top whatever the page's safe area is.
struct TVTopRowSlot<Row: View>: ViewModifier {
    let row: Row
    var hidden = false
    /// The row's top edge from the screen's top; Music's page raises it to 59 (T458), the catalog pages keep 50.
    var top: CGFloat = TVTopRowMetrics.top
    @State private var safeTop: CGFloat = 0
    func body(content: Content) -> some View {
        content
            .background(GeometryReader { proxy in
                Color.clear
                    .onAppear { safeTop = proxy.safeAreaInsets.top }
                    .onChange(of: proxy.safeAreaInsets.top) { _, new in safeTop = new }
            })
            .safeAreaInset(edge: .top, spacing: 0) {
                row
                    .offset(y: top - safeTop)
                    .frame(height: max(0, TVTopRowMetrics.contentTop - safeTop), alignment: .top)
                    .opacity(hidden ? 0 : 1).disabled(hidden)
                    .animation(.easeOut(duration: 0.2), value: hidden)
            }
    }
}

/// Whether the page's top row has scrolled out of view, for a button that shares its row but sits outside the modifier.
struct TVTopRowScrolledKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// Watches the page's vertical scroll. A row of chips scrolling sideways inside the page reports nothing.
struct TVTopRowScroll: ViewModifier {
    @Binding var scrolled: Bool
    private enum Reading { case top, down, sideways }
    @ViewBuilder func body(content: Content) -> some View {
        if #available(tvOS 18, *) {
            content.onScrollGeometryChange(for: Reading.self) { geometry in
                if geometry.contentSize.height <= geometry.containerSize.height + 1 { return .sideways }
                return geometry.contentOffset.y + geometry.contentInsets.top > 60 ? .down : .top
            } action: { _, reading in
                if reading != .sideways { scrolled = reading == .down }
            }
        } else {
            content
        }
    }
}

/// A magnifier pinned at the page's top right, as a focus section so pressing up from anywhere on the page reaches it.
/// It opens the system search keyboard full screen, over the page: Back closes it, and so does a submitted search.
struct TVSearchEntry: ViewModifier {
    @Binding var text: String
    let prompt: String
    /// What sits at the top left, on the magnifier's row (a source page's name).
    var leading: AnyView? = nil
    /// Buttons just before the magnifier, in the same row (Music's settings).
    var trailing: AnyView? = nil
    /// Lifts the magnifier into the row of the back button (Music's page), so the content starts right under that row.
    var lift: CGFloat = 0
    /// How far up the back button's row is from the bar's usual place: the magnifier shares that row, so there is no empty band
    /// between the title and the content. (The bar's own height is then not counted: `lift > 0` makes it 0 high.)
    static let topRowLift: CGFloat = 92
    /// A page that draws its own magnifier in its content (Music's first row, so it scrolls with the page and the remote
    /// reaches it with Up) opens the keyboard through this instead of the fixed bar at the top.
    var external: Binding<Bool>? = nil
    /// The magnifier alone is gone (a drive's folder list has nothing to search in place), while the row's
    /// leading — the source-switch capsule — stays: hiding the whole row there left no way to switch source (R43).
    var magnifierHidden = false
    /// Every page (R44): scrolling down hides the whole top row (source-switch
    /// capsule, 刷视频, magnifier above all) so it stops covering the content;
    /// scrolling back to the top brings it back.
    var hidesOnScroll = true
    /// A panel that sets its own side and top margin (the source popup): leading, magnifier and top use it instead of the page gutter.
    var inset: CGFloat? = nil
    /// The leading's own left margin when it differs from the gutter: the Discover tab's capsule keeps its 225 gap after
    /// the collapsed tab pill (T581).
    var leadingPadding: CGFloat? = nil
    /// The magnifier's own right margin when it differs from the gutter (the library page's measured 50).
    var trailingPadding: CGFloat? = nil
    /// The row's own top padding in the un-lifted layout when it differs from the default 8 (the library page's 38).
    var rowTop: CGFloat? = nil
    /// Visual-only vertical shift of the un-lifted row (R49): the Discover tab's source page raises its row onto
    /// the tab pill's centre line without changing the inset's height, so the content, scroll and focus geometry
    /// below stay exactly as R48 left them (no geometry reader, no lifted slot).
    var rowOffsetY: CGFloat = 0
    /// The page runs its own search presentation instead of the built-in keyboard (the library page's search sheet).
    var onMagnifier: (() -> Void)? = nil
    /// The deterministic horizontal-only rule (Dong, T600): gated, the magnifier joins the focus graph only when the
    /// page's gate arms it. nil on pages whose row has no button left of the magnifier: there it stays reachable.
    var gate: TVMagnifierGate? = nil
    /// The lifted row's top edge from the screen's top: Music's page uses 59 (T458), everything else keeps the default.
    var top: CGFloat = TVTopRowMetrics.top
    let onSubmit: () -> Void
    @State private var entering = false
    /// The magnifier is rarely used, so with other buttons on its row it never takes focus by itself (Dong, T551): entering
    /// the page or pressing up from the content lands on the row's other button, and the magnifier is reached by moving right.
    @Namespace private var rowScope
    @FocusState private var magnifierFocused: Bool
    /// The page has scrolled down: the top row has left the screen with its content and is out of reach (T418).
    @State private var scrolled = false

    func body(content: Content) -> some View {
        if let external {
            content.fullScreenCover(isPresented: external) { keyboard(dismiss: { external.wrappedValue = false }) }
        } else {
            bar(content)
        }
    }

    private var row: some View {
        HStack(alignment: .center, spacing: 0) {
            if let leading { leading.padding(.leading, leadingPadding ?? inset ?? Layout.gutter).prefersDefaultFocus(true, in: rowScope) }
            Spacer(minLength: 0)
            if let trailing { trailing.padding(.trailing, 20).prefersDefaultFocus(leading == nil, in: rowScope) }
            if !magnifierHidden { magnifier }
        }
        .frame(maxWidth: .infinity)
        .focusScope(rowScope)
        .focusSection()
        // The focus leaving the magnifier disarms the gate: the engine's next vertical pick skips it again (T600).
        .onChange(of: gate?.focus.wrappedValue) { _, focused in if focused == false { gate?.armed.wrappedValue = false } }
        .padding(.trailing, trailingPadding ?? inset ?? Layout.gutter)
    }

    @ViewBuilder private var magnifier: some View {
        let button = Button { if let onMagnifier { onMagnifier() } else { entering = true } } label: { Image(systemName: "magnifyingglass") }
            .glassPill()
            .accessibilityLabel(prompt)
            .accessibilityIdentifier("search.entry")
        if let gate {
            // Out of the focus graph until the page's gate arms it: Up and Down moves skip it, they never enter (T600).
            button.focused(gate.focus).focusable(gate.armed.wrappedValue)
        } else {
            button.focused($magnifierFocused)
        }
    }

    @ViewBuilder private func bar(_ content: Content) -> some View {
        if lift > 0 {
            // The page's top row, on the line of the back button: placed from the screen's top, not from the page's
            // safe area, which differs from page to page (T424).
            content
                .modifier(TVTopRowScroll(scrolled: $scrolled))
                .preference(key: TVTopRowScrolledKey.self, value: scrolled)
                // R44: every page hides the row once scrolled down and shows it again at the top.
                .modifier(TVTopRowSlot(row: row, hidden: hidesOnScroll && scrolled, top: top))
                .fullScreenCover(isPresented: $entering) { keyboard(dismiss: { entering = false }) }
        } else {
            content
                .modifier(TVTopRowScroll(scrolled: $scrolled))
                .preference(key: TVTopRowScrolledKey.self, value: scrolled)
                .safeAreaInset(edge: .top, spacing: 0) {
                    // R44: as in the lifted layout above — the row fades out scrolled
                    // down, back in at the top. The inset keeps its
                    // height either way, so the covers never jump.
                    row.padding(.top, rowTop ?? inset ?? 8).padding(.bottom, 8).offset(y: rowOffsetY)
                        .opacity(hidesOnScroll && scrolled ? 0 : 1)
                        .disabled(hidesOnScroll && scrolled)
                        .animation(.easeOut(duration: 0.2), value: scrolled)
                }
                .fullScreenCover(isPresented: $entering) { keyboard(dismiss: { entering = false }) }
        }
    }

    private func keyboard(dismiss: @escaping () -> Void) -> some View {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // The remote's keyboard has no return key: this is what runs the typed search.
                    if !typed.isEmpty {
                        SearchQueryButton(query: typed) { dismiss(); onSubmit() }.accessibilityIdentifier("search.submit")
                    }
                }.pageContainer()
            }
            .searchable(text: $text, prompt: Text(prompt))
            .onSubmit(of: .search) { dismiss(); onSubmit() }
            .screenBackdrop()
        }
    }
}
#endif

/// Neutral filters reserve high contrast for the current selection.
/// Set by `ScrollStrip` while the user drags it, so the chip under the pointer ignores the mouse-up.
@MainActor final class StripDrag { var active = false }
extension EnvironmentValues { @Entry var stripDrag: StripDrag? = nil }
/// Draws `controlButton()` and the source chips as Liquid Glass where the system has it. On by default; a page turns it
/// off for controls that sit on a surface of their own, where a flat fill reads better than glass on glass.
extension EnvironmentValues { @Entry var glassControls = true }

/// A horizontal chip row: a `ScrollStrip` (drag and arrows on Mac), or a plain focus-driven
/// scroll view on tvOS.
struct ChipRow<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        #if os(tvOS)
        // Unclipped so a focused chip's lift and glow aren't cut at the row's ends.
        ScrollView(.horizontal, showsIndicators: false) { content.padding(.vertical, 8) }.scrollClipDisabled()
        #else
        // Room inside the strip's clip for the glass chips' edges and hover growth, given back
        // outside so the first chip still lines up with the page.
        ScrollStrip { content.padding(.horizontal, 6) }.padding(.horizontal, -6)
        #endif
    }
}

#if os(tvOS)
/// The shared grid and card label for the two Switch Source popups on Apple TV.
enum TVSourcePickerGridLayout {
    static let columnCount = 3
    static let spacing: CGFloat = 9
}

struct TVSourcePickerGrid<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        let spacing = TVSourcePickerGridLayout.spacing
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: TVSourcePickerGridLayout.columnCount),
                  spacing: spacing) { content }
    }
}

struct TVSourcePickerLabel: View {
    let name: String
    let symbol: String
    let selected: Bool
    @State private var slot: CGFloat = 0

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 28).accessibilityHidden(true)
            // A long channel name (@movielover8888_film3) marquees inside its grid cell instead of
            // spilling over the next column: the slot is measured from the cell, never the text.
            Color.clear.frame(height: 36).frame(maxWidth: .infinity)
                .background(GeometryReader { proxy in
                    Color.clear.onAppear { slot = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in slot = width }
                })
                .overlay(alignment: .leading) {
                    if slot > 0 { SourceMarqueeText(text: name, slotWidth: slot, alignment: .leading) }
                }
                .clipped()
                .allowsHitTesting(false) // scrolling long names never eat the card's tap/focus press
            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
        }
        .font(.system(size: 30, weight: .medium)).padding(.horizontal, 28).padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .clipped()
    }
}
#endif

/// One line of text in a capped slot: short names take only their own width (source chips hug
/// their text, 夸克 narrow, 百度网盘 wider), and a name past the cap scrolls slowly back and forth
/// (marquee) inside it instead of widening its chip or truncating. The cap is explicit and the
/// text is clipped to it: a `maxWidth: .infinity` frame here reported the text's full ideal width
/// inside the horizontally scrolling chip rows, so long names spilled over the neighbouring chips.
struct SourceMarqueeText: View {
    let text: String
    /// The widest the text may get before it marquees; narrower names shrink the chip to fit.
    let slotWidth: CGFloat
    /// Where a name that fits sits in its slot (chips centre it, picker rows lead it).
    var alignment: Alignment = .center
    @State private var textWidth: CGFloat = 0
    private var overflow: CGFloat { max(0, textWidth - slotWidth) }

    /// The offset at a moment: a 1s pause, slide left at ~28 pt/s to the end, a 1s pause, slide back.
    private func shift(at date: Date) -> CGFloat {
        guard overflow > 1 else { return 0 }
        let scroll = Double(overflow) / 28
        let cycle = scroll * 2 + 2
        let t = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycle)
        if t < 1 { return 0 }
        if t < 1 + scroll { return -CGFloat((t - 1) * 28) }
        if t < 2 + scroll { return -overflow }
        return -overflow + CGFloat((t - 2 - scroll) * 28)
    }

    @ViewBuilder var body: some View {
        Group {
            if overflow > 1 {
                TimelineView(.animation) { context in label(offset: shift(at: context.date)) }
            } else {
                label(offset: 0)
            }
        }
        .onChange(of: text) { _, _ in textWidth = 0 }
        .accessibilityLabel(text)
    }

    private func label(offset: CGFloat) -> some View {
        Text(text).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .background(GeometryReader { proxy in
                Color.clear.onAppear { textWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, width in textWidth = width }
            })
            .offset(x: offset)
            .frame(maxWidth: slotWidth, alignment: overflow > 1 ? .leading : alignment)
            .clipped()
    }
}

struct Chip: View {
    let title: String
    var selected = false
    var fill = false
    /// Leads with the Bilibili mark.
    var mark = false
    /// A status dot after the title, such as a source's health.
    var dot: Color? = nil
    /// A small line under the title: an episode's file (4K · 5.2G, or its media badges).
    var subtitle: EpisodeFileInfo.Detail? = nil
    /// Finished, such as a comic chapter read to the end: a small checkmark, and a dimmed title unless selected.
    var read = false
    /// A capped chip width (source switching): the chip hugs its name up to this width, and a
    /// longer name marquees inside instead of widening the chip past it.
    var maxWidth: CGFloat? = nil
    /// A small status word after the title (失效 / 检测中 / 未知 for a drive share line).
    var badge: String? = nil
    /// Greyed out, such as a drive share line whose link is dead. Still tappable.
    var dimmed = false
    let action: () -> Void
    @Environment(\.stripDrag) private var drag
    var body: some View {
        let button = Button { if drag?.active != true { action() } } label: {
            HStack(spacing: 5) {
                if mark { BilibiliGlyph(size: 22).foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(BilibiliMark.blue)) }
                if read { Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)) }
                if let subtitle {
                    VStack(spacing: 0) { Text(title).lineLimit(1); EpisodeFileDetail(detail: subtitle) }
                } else if let maxWidth {
                    // The slot is what is left of the cap after the row's padding and extras.
                    let extras: CGFloat = (mark ? 27 : 0) + (read ? 19 : 0) + (dot != nil ? 17 : 0)
                        + (badge.map { CGFloat($0.count) * 15 + 5 } ?? 0)
                    SourceMarqueeText(text: title, slotWidth: max(40, maxWidth - 8 - extras))
                        .opacity(read && !selected ? 0.6 : 1)
                } else {
                    Text(title).lineLimit(1).opacity(read && !selected ? 0.6 : 1)
                }
                if let badge { Text(badge).font(.system(size: 13, weight: .medium)).opacity(0.65).lineLimit(1) }
                if let dot { Image(systemName: "circle.fill").font(.system(size: 12)).foregroundStyle(dot) }
            }.padding(.horizontal, 4).frame(maxWidth: maxWidth).clipped().frame(maxWidth: fill ? .infinity : nil)
            .opacity(dimmed && !selected ? 0.45 : 1)
        }.accessibilityAddTraits(selected ? [.isSelected] : [])
        #if os(tvOS)
        button.buttonStyle(TVChipStyle(selected: selected))
        #else
        button.buttonStyle(FilterChipStyle(selected: selected))
        #endif
    }
}

/// Two-line card title that always takes two lines of height (so cards in a grid row match)
/// but centres a one-line title instead of leaving a gap under it.
struct CardTitle: View {
    let text: String
    var body: some View {
        Text(text).lineLimit(2, reservesSpace: true).hidden()
            .overlay(alignment: .leading) {
                Text(text).lineLimit(2).foregroundStyle(.primary)
            }
            .font(.headline).multilineTextAlignment(.leading)
            .accessibilityElement(children: .ignore).accessibilityLabel(text)
    }
}

struct SectionHeader: View {
    private var sectionFont: Font {
        #if os(tvOS)
        .system(size: 30, weight: .semibold)
        #else
        .title2.weight(.bold)
        #endif
    }
    let title: String
    var action: (() -> Void)?
    var body: some View {
        if let action {
            Button(action: action) {
                HStack(spacing: 6) {
                    Text(title).font(sectionFont)
                    Image(systemName: "chevron.right").font(.subheadline.weight(.bold)).foregroundStyle(.secondary)
                    #if !os(tvOS)
                    Spacer(minLength: 0)
                    #endif
                }.contentShape(Rectangle()).foregroundStyle(.primary)
            }.buttonStyle(.plain)
            #if os(tvOS)
            // The focus highlight hugs the title instead of spanning the screen.
            .frame(maxWidth: .infinity, alignment: .leading)
            #endif
        } else {
            Text(title).font(sectionFont)
        }
    }
}

/// A cover's average colour, for backdrops tinted by the artwork, as the music player has. It
/// shares the posters' cache, so a cover already on screen costs no download.
enum PosterPalette {
    static func average(_ url: URL, headers: [String: String] = [:]) async -> Color? {
        guard let bitmap = try? await PosterLoader.shared.load(PosterResource(url: url, headers: headers)) else { return nil }
        let image = CIImage(cgImage: bitmap.image)
        guard let output = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent)])?.outputImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext(options: [.workingColorSpace: NSNull()]).render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                               format: .RGBA8, colorSpace: nil)
        return Color(red: Double(pixel[0]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[2]) / 255)
    }

    #if os(macOS)
    /// A few of the cover's most colourful patches, distinct from one another, for backdrops that drift between
    /// them (the detail page's aurora). Empty when the cover can't be read.
    static func colors(_ url: URL, headers: [String: String] = [:], count: Int = 4) async -> [Color] {
        guard let bitmap = try? await PosterLoader.shared.load(PosterResource(url: url, headers: headers)) else { return [] }
        // A 6×6 thumbnail: each pixel is a patch of the cover, averaged.
        let side = 6
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(bitmap.image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return [] }
        let chroma = { (rgb: SIMD3<Double>) in rgb.max() - rgb.min() }
        let patches = stride(from: 0, to: pixels.count, by: 4)
            .map { SIMD3(Double(pixels[$0]), Double(pixels[$0 + 1]), Double(pixels[$0 + 2])) / 255 }
            .sorted { chroma($0) > chroma($1) }
        var picked: [SIMD3<Double>] = []
        for patch in patches where picked.count < count && picked.allSatisfy({ (($0 - patch) * ($0 - patch)).sum() > 0.04 }) {
            picked.append(patch)
        }
        return picked.map { Color(red: $0.x, green: $0.y, blue: $0.z) }
    }
    #endif

    /// The cover itself, from the same cache, for the Lock Screen and Control Center.
    static func image(_ url: URL, headers: [String: String] = [:]) async -> CGImage? {
        try? await PosterLoader.shared.load(PosterResource(url: url, headers: headers)).image
    }

    /// The cover if it is already decoded in memory, read at once, so a view made again can draw it in its first frame.
    static func cachedImage(_ url: URL, headers: [String: String] = [:]) -> CGImage? {
        PosterLoader.shared.cached(PosterResource(url: url, headers: headers))?.image
    }
}

private final class PosterBitmap: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

private actor PosterLoader {
    static let shared = PosterLoader()
    /// NSCache is safe to use from any thread, which `cached` does.
    private nonisolated(unsafe) let cache = NSCache<NSString, PosterBitmap>()
    private var pending: [PosterResource: Task<PosterBitmap, Error>] = [:]
    private var revision = MediaCache.shared.revision
    init() { cache.countLimit = 96; cache.totalCostLimit = 48 * 1024 * 1024 }

    /// A cover already decoded in memory, read at once: a view made again for a cover it showed before draws it in its
    /// first frame, instead of the placeholder until `load` answers.
    nonisolated func cached(_ resource: PosterResource) -> PosterBitmap? { cache.object(forKey: resource.cacheKey as NSString) }

    func load(_ resource: PosterResource) async throws -> PosterBitmap {
        let current = MediaCache.shared.revision
        if revision != current { cache.removeAllObjects(); revision = current }
        let key = resource.cacheKey as NSString
        if let image = cache.object(forKey: key) { return image }
        if let task = pending[resource] { return try await task.value }
        let task = Task {
            let disk = MediaCache.shared
            let ticket = disk.ticket()
            let scope = PosterResource.artworkScope(resource.url)
            let cached = disk.data(for: resource.cacheKey, kind: .artwork, scope: scope)
            let data: Data
            if let cached { data = cached }
            // Saved songs keep their covers, for listening with no connection.
            else if let saved = try? Data(contentsOf: MusicDownloadLibrary.artworkFile(for: resource.url)) { data = saved }
            else { data = try await HTTPClient().get(resource.url, headers: resource.headers).0 }
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 720,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else {
                throw NSError(domain: "PosterLoader", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid poster image"])
            }
            if cached == nil {
                disk.store(data, for: resource.cacheKey, kind: .artwork, scope: scope, ttl: 30 * 86400, ticket: ticket)
            }
            return PosterBitmap(image)
        }
        pending[resource] = task
        do {
            let bitmap = try await task.value
            pending[resource] = nil
            if current == MediaCache.shared.revision { cache.setObject(bitmap, forKey: key, cost: bitmap.image.bytesPerRow * bitmap.image.height) }
            return bitmap
        } catch { pending[resource] = nil; throw error }
    }
}

struct PosterImage: View {
    let url: URL?
    var headers: [String: String] = [:]
    /// Shown until the image loads, and when there is none.
    var symbol = "film"
    /// Receives the loaded image's width over height, for a frame that shows the whole cover.
    var aspect: Binding<CGFloat?>? = nil
    @State private var bitmap: PosterBitmap?
    #if os(tvOS)
    @Environment(\.coverOverlays) private var overlays
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif
    private var resource: PosterResource? { url.map { PosterResource(url: $0, headers: headers) } }
    /// The loaded image or, until it arrives, the one the loader already holds for this address (#857).
    private var shown: PosterBitmap? { bitmap ?? resource.flatMap { PosterLoader.shared.cached($0) } }
    var body: some View {
        artwork(shown)
        .contentShape(.rect)
        .task(id: resource) {
            bitmap = nil
            guard let resource else { return }
            // R107: one transient failure left the placeholder until the view was remade
            // (manual refresh). Retry a couple of times before settling for it.
            for attempt in 0..<3 {
                if let image = try? await PosterLoader.shared.load(resource), !Task.isCancelled {
                    bitmap = image
                    aspect?.wrappedValue = CGFloat(image.image.width) / CGFloat(max(image.image.height, 1))
                    return
                }
                if Task.isCancelled { return }
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(600 * (attempt + 1))) }
            }
        }
    }

    #if os(tvOS)
    /// One image, cropped to the frame and never clipped: a borderless button lifts the first image in its label and
    /// draws the glass rim around it, which a clip would cut off, as on Discover's covers.
    private func artwork(_ bitmap: PosterBitmap?) -> some View {
        GeometryReader { proxy in
            Image(decorative: baked(Self.cover(bitmap?.image, proxy.size), proxy.size), scale: 1).resizable()
                .overlay { if bitmap == nil { Image(systemName: symbol).font(.title2).foregroundStyle(.white.opacity(0.55)) } }
                .preference(key: CardCoverHeightKey.self, value: proxy.size.height)
        }
    }

    static let placeholder: CGImage = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
        UIColor(white: 0.2, alpha: 1).setFill(); context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    }.cgImage!

    /// The cover with its `coverOverlay`s painted in, so the lift moves, grows and tilts them with the artwork.
    private func baked(_ cover: CGImage, _ size: CGSize) -> CGImage {
        guard !overlays.isEmpty, size.width > 0, size.height > 0 else { return cover }
        let renderer = ImageRenderer(content: ZStack {
            Image(decorative: cover, scale: 1).resizable()
            CoverOverlayLayers(overlays: overlays)
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, colorScheme).environment(\.locale, locale)
        .environment(\.layoutDirection, layoutDirection).environment(\.dynamicTypeSize, dynamicTypeSize)
        .environment(\.bakingCover, true))
        renderer.scale = displayScale
        return renderer.cgImage ?? cover
    }

    /// The middle of the image at the frame's shape, as a fill would show it.
    static func cover(_ image: CGImage?, _ size: CGSize) -> CGImage {
        guard let image else { return placeholder }
        guard size.width > 0, size.height > 0 else { return image }
        let width = CGFloat(image.width), height = CGFloat(image.height), shape = size.width / size.height
        let rect = width / height > shape
            ? CGRect(x: (width - height * shape) / 2, y: 0, width: height * shape, height: height)
            : CGRect(x: 0, y: (height - width / shape) / 2, width: width, height: width / shape)
        return image.cropping(to: rect.integral) ?? image
    }
    #else
    private func artwork(_ bitmap: PosterBitmap?) -> some View {
        ZStack {
            Color(white: 0.20)
            Image(systemName: symbol).font(.title2).foregroundStyle(.white.opacity(0.55))
            if let bitmap { Color.clear.overlay { Image(decorative: bitmap.image, scale: 1).resizable().scaledToFill() } }
        }
        // A filled cover is wider than its frame; clip its drawing and its hit area, or the overflow
        // lies over the neighbouring cards and takes their clicks.
        .clipped()
    }
    #endif
}

struct PosterCard: View {
    let name: String
    let poster: URL?
    let headers: [String: String]
    let remarks: String
    /// Shown while there is no cover.
    var symbol = "film"
    /// A drive file's media badges (4K, Dolby Vision): its caption is the title its name gives, without them.
    var badges: [MediaBadge] = []
    init(name: String, poster: URL?, headers: [String: String] = [:], remarks: String = "", symbol: String = "film",
         badges: [MediaBadge] = []) {
        self.name = name; self.poster = poster; self.headers = headers; self.remarks = remarks; self.symbol = symbol
        self.badges = badges
    }
    init(video: Video) {
        name = video.name; poster = video.poster; headers = video.posterHeaders; remarks = video.remarks
    }
    init(recommendation: Recommendation) {
        name = recommendation.name; poster = recommendation.poster?.url
        headers = recommendation.poster?.headers ?? [:]; remarks = recommendation.remarks
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.clear.aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay { PosterImage(url: poster, headers: headers, symbol: symbol) }
                .posterClip(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .coverOverlay(alignment: .bottomLeading) {
                    if !remarks.isEmpty {
                        Text(remarks).font(.caption2.weight(.semibold)).lineLimit(1)
                            .foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 3)
                            .glassSurface(.regular.tint(.black.opacity(0.45)), in: Capsule()).padding(8)
                    }
                }
                // Two at most, the resolution and the range, as posters' quality corners do (Kometa, Emby's overlays).
                .coverOverlay(alignment: .topLeading) {
                    if !badges.isEmpty { MediaBadgeRow(badges: badges, size: MediaBadgeMetrics.poster, onPicture: true, limit: 2).padding(8) }
                }
            // One line, cut with an ellipsis: a title that wrapped made its card taller than the rest of the row.
            Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                .lineLimit(1).truncationMode(.tail).cardCaption()
        }
    }
}

extension View {
    /// Text selection where the platform supports it (not tvOS).
    @ViewBuilder func selectable() -> some View {
        #if os(tvOS)
        self
        #else
        textSelection(.enabled)
        #endif
    }
}

// MARK: Skeleton loading

struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let period = 1.35
    func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion {
                // The band's place comes from the clock, laid out at the placeholder's current size every frame. A
                // repeating SwiftUI animation also repeated whatever else changed when it started: the page (#512),
                // then the band's own size from the grid's first layout, so the glow stopped short of the card's
                // bottom. No implicit animation is involved now, and every placeholder sweeps in step.
                TimelineView(.animation) { timeline in
                    let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period) / Self.period
                    GeometryReader { proxy in
                        LinearGradient(colors: [.clear, .white.opacity(0.20), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: proxy.size.width * 0.6, height: proxy.size.height)
                            .offset(x: -proxy.size.width * 0.6 + phase * proxy.size.width * 1.6)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}

struct SkeletonBlock: View {
    var cornerRadius: CGFloat = 12
    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.primary.opacity(0.09))
            .modifier(Shimmer())
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct PosterSkeletonGrid: View {
    var count = 12
    var body: some View {
        LazyVGrid(columns: Layout.posterColumns, spacing: Layout.gridRowSpacing) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    Color.clear.aspectRatio(2.0 / 3.0, contentMode: .fit).overlay { SkeletonBlock(cornerRadius: 20) }
                    SkeletonBlock(cornerRadius: 6).frame(height: 14)
                    SkeletonBlock(cornerRadius: 6).frame(width: 70, height: 12)
                }
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(L10n.text("Loading…"))
    }
}

struct ChannelSkeletonGrid: View {
    var count = 12
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.cardMin), spacing: 12)], spacing: 12) {
            ForEach(0..<count, id: \.self) { _ in
                HStack(spacing: 14) {
                    SkeletonBlock(cornerRadius: 14).frame(width: 50, height: 50)
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(cornerRadius: 6).frame(maxWidth: 170).frame(height: 14)
                        SkeletonBlock(cornerRadius: 6).frame(width: 90, height: 10)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12).contentPanel()
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(L10n.text("Loading channels…"))
    }
}

struct ChipSkeletonRow: View {
    var body: some View {
        // The chips live in an overlay: their fixed widths sum wider than a phone (524pt), and a `frame(maxWidth: .infinity)`
        // around them grew to that sum instead of the offered width, so the loading VStack, its banner and the poster
        // skeleton were all laid out wider than the screen and cut off at both sides (user 12-07 00:14 T463, again 12-08
        // 18:33). An overlay never changes the size of what it sits on: the row is as wide as the page, lead from the left,
        // and the overflow is clipped like the real scrolling category bar.
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .overlay(alignment: .leading) {
                HStack(spacing: 8) {
                    ForEach([64, 88, 72, 100, 76, 84], id: \.self) { width in
                        SkeletonBlock(cornerRadius: 18).frame(width: CGFloat(width), height: 36)
                    }
                }
                .fixedSize()
            }
            .clipped()
            .accessibilityHidden(true)
    }
}

extension View {
    /// While a page is still loading it may have no focusable control. tvOS then sends
    /// the Menu/Back press to the system, which leaves the app instead of going back.
    /// `takeFocus` claims focus for pages with nothing else to focus (a video page's header).
    @ViewBuilder func loadingFocus(takeFocus: Bool = false, onExit: @escaping () -> Void) -> some View {
        #if os(tvOS)
        modifier(LoadingFocus(takeFocus: takeFocus, onExit: onExit))
        #else
        self
        #endif
    }
}

#if os(tvOS)
/// tvOS does not move focus onto a plain focusable view in a newly pushed page, so the view takes
/// it once the push settles. Without focus the Back press never reaches `onExitCommand`.
private struct LoadingFocus: ViewModifier {
    let takeFocus: Bool
    let onExit: () -> Void
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.focusable().focused($focused).onExitCommand(perform: onExit)
            .task {
                guard takeFocus else { return }
                try? await Task.sleep(for: .milliseconds(300))
                focused = true
            }
    }
}
#endif

struct DetailSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 10) {
                SkeletonBlock(cornerRadius: 6).frame(height: 14)
                SkeletonBlock(cornerRadius: 6).frame(height: 14)
                SkeletonBlock(cornerRadius: 6).frame(maxWidth: 260).frame(height: 14)
            }
            VStack(alignment: .leading, spacing: 12) {
                SkeletonBlock(cornerRadius: 6).frame(width: 110, height: 18)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.episodeMin), spacing: 10)], spacing: 10) {
                    ForEach(0..<10, id: \.self) { _ in SkeletonBlock(cornerRadius: 20).frame(height: 40) }
                }
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(L10n.text("Loading details…"))
    }
}

/// What a loading card shows. `reason` explains a slow load and appears after `LoadingCard.patience`.
struct LoadingProgress {
    var title: String
    var detail: String? = nil
    var fraction: Double? = nil
    var reason: String? = nil
    /// The last steps taken, newest last; the card shows the latest two under the detail.
    var steps: [String] = []
}

extension LoadingProgress {
    /// A source request: the plugin's live stage and the server it waits on, or the site's server.
    static func source(_ site: Site, origin: URL, title: String) -> LoadingProgress {
        if site.runtime == .jar {
            guard let state = PluginPreparation.snapshot(site: site, origin: origin) else { return LoadingProgress(title: title) }
            return LoadingProgress(title: state.stage == .loading ? title : state.stage.title,
                                   detail: state.detail, fraction: state.fraction, reason: state.reason)
        }
        return server(URL(string: site.api)?.host(), title: title)
    }

    /// A plain request to one server.
    static func server(_ host: String?, title: String) -> LoadingProgress {
        guard let host, !host.isEmpty else { return LoadingProgress(title: title) }
        return LoadingProgress(title: title, detail: L10n.text("Waiting for %@", host),
                               reason: L10n.text("%@ is responding slowly. The server may be busy or far away; you can keep waiting or try another source.", host))
    }
}

/// Time since this view appeared, for inline waits too small for a `LoadingCard`.
struct ElapsedTime: View {
    @State private var started = Date()
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            Text(Duration.seconds(max(0, Int(timeline.date.timeIntervalSince(started)))).formatted(.time(pattern: .minuteSecond)))
                .monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// Every wait starts as a spinner; after `quiet` seconds the card takes its place with what it waits on and how
/// long it has run, and past `patience` seconds why it is still loading. A card across the page column, like the
/// rows around it, re-polled twice a second.
struct LoadingCard: View {
    static let quiet: TimeInterval = 1.5
    static let patience: TimeInterval = 10
    /// The width of a compact card, for one over a video or alone in an empty page.
    static let compact: CGFloat = 620
    /// Hides the card for waits shorter than this, such as the brief stall after every seek.
    var appearAfter: TimeInterval = 0
    var maxWidth: CGFloat = .infinity
    let progress: () -> LoadingProgress
    @State private var started = Date()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(started))
            let speaks = elapsed >= appearAfter + Self.quiet
            Group {
                if speaks {
                    card(progress(), elapsed: Int(elapsed)).transition(.opacity)
                } else if elapsed >= appearAfter {
                    ProgressView().frame(maxWidth: maxWidth).padding(.vertical, 14).transition(.opacity)
                }
            }
            .animation(.smooth(duration: 0.3), value: speaks)
        }
    }

    private func card(_ state: LoadingProgress, elapsed: Int) -> some View {
        let explains = Double(elapsed) >= Self.patience && state.reason != nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                ProgressView().appControlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title).font(.callout.weight(.semibold)).lineLimit(1)
                    if let detail = state.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    ForEach(Array(state.steps.suffix(2).enumerated()), id: \.offset) { _, step in
                        Text(step).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: 16)
                Text(Duration.seconds(elapsed).formatted(.time(pattern: .minuteSecond)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let fraction = state.fraction {
                ProgressView(value: fraction).progressViewStyle(.linear).tint(Brand.accent)
            }
            if explains, let reason = state.reason {
                // Not `fixedSize`: asked how small it can be, a text fixed that way answers with its height at no width,
                // hundreds of points, and on the Mac the window's content then grew past the window (the sidebar slid
                // up and the card left the bottom) ten seconds into a slow load.
                Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(4).multilineTextAlignment(.leading)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: maxWidth, alignment: .leading)
        .glassSurface(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .combine)
        .animation(.smooth(duration: 0.25), value: state.title)
        .animation(.smooth(duration: 0.25), value: explains)
    }
}

#if os(tvOS)
/// Apple TV's surfaces, in the colour theme.
enum TVStyle {
    static var background: Color { ColorThemes.shared.current.palette.backdropDark }
    static var surface: Color { ColorThemes.shared.current.palette.tvSurface }
    static var raised: Color { ColorThemes.shared.current.palette.tvRaised }
}
/// Tiles that draw their own surface and light it up on focus (`\.isFocused` reaches the label),
/// so there is no second plate around them: just the lift.
private struct TVTileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Tile(configuration: configuration) }
    private struct Tile: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.98 : focused ? 1.05 : 1)
                .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: 24, y: 14)
                .animation(.easeOut(duration: 0.18), value: focused)
        }
    }
}
/// The whole label lifts under focus with a light glass rim. `plate` lays Liquid Glass under rows that have no surface
/// of their own; it bleeds into the gutter so the layout size stays the same.
struct TVEpisodeCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Card(configuration: configuration) }
    private struct Card: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
            configuration.label
                .padding(14)
                .background(focused ? Color.white.opacity(0.16) : Color.white.opacity(0.05), in: shape)
                .overlay { shape.strokeBorder(focused ? Color.white : Color.white.opacity(0.14), lineWidth: focused ? 4 : 1) }
                .scaleEffect(configuration.isPressed ? 0.98 : focused ? 1.04 : 1)
                .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: 24, y: 14)
                .animation(.easeOut(duration: 0.18), value: focused)
        }
    }
}
private struct TVPanelStyle: ButtonStyle {
    let cornerRadius: CGFloat
    var plate = false
    func makeBody(configuration: Configuration) -> some View { Panel(configuration: configuration, style: self) }
    private struct Panel: View {
        let configuration: ButtonStyleConfiguration
        let style: TVPanelStyle
        @Environment(\.isFocused) private var focused
        var body: some View {
            let inset: CGFloat = style.plate ? 12 : 0
            let shape = RoundedRectangle(cornerRadius: style.cornerRadius + inset, style: .continuous)
            configuration.label
                .padding(inset)
                .background {
                    if style.plate { Color.clear.glassSurface(focused ? .regular.tint(.white.opacity(0.18)).interactive() : .identity, in: shape) }
                }
                .overlay {
                    shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.85), .white.opacity(0.18), .white.opacity(0.45)],
                                                      startPoint: .top, endPoint: .bottom), lineWidth: 2)
                        .opacity(focused ? 1 : 0)
                }
                .padding(-inset)
                .scaleEffect(configuration.isPressed ? 0.98 : focused ? (style.plate ? 1.03 : 1.06) : 1)
                .shadow(color: .black.opacity(focused ? 0.45 : 0), radius: 24, y: 14)
                .animation(.easeOut(duration: 0.18), value: focused)
        }
    }
}
#endif

extension View {
    /// A round icon button in the player's top bar. `reach`: on iPhone and iPad, points around the circle that take
    /// its taps too, with the layout unchanged.
    @ViewBuilder func chromeButton(reach: CGFloat = 0) -> some View {
        #if os(iOS)
        buttonStyle(ChromeButtonStyle(reach: reach))
        #elseif os(macOS)
        modifier(MacChromeButton())
        #else
        controlButton().buttonBorderShape(.circle).appControlSize(.large)
        #endif
    }

    /// Solid, high-contrast controls. Glass styles take their fill from the tint, which made
    /// prominent labels vanish against a white fill.
    @ViewBuilder func controlButton(prominent: Bool = false) -> some View {
        #if os(tvOS)
        // On tvOS the only highlight is focus: a coloured primary button beside a white focused one
        // left people unsure which was focused, so every control is the same glass until focused.
        buttonStyle(TVControlStyle())
        #else
        buttonStyle(ContentControlStyle(prominent: prominent))
        #endif
    }
    @ViewBuilder func controlBackdrop() -> some View {
        #if os(tvOS)
        background(Color.clear.glassSurface(.regular, in: .rect))
        #else
        background(.bar)
        #endif
    }
}
#if os(tvOS)
/// Every control on Apple TV is Liquid Glass, as the chips are: clear at rest, white on focus. Solid plates beside
/// glass chips read as two kinds of button, and the white of focus is the only highlight.
private struct TVControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { TVChipStyle(selected: false).makeBody(configuration: configuration) }
}
#endif

#if os(tvOS)
/// A list row on tvOS: the focused row floats on a Liquid Glass capsule, never a square plate, padded so
/// its leading content never meets the edge. It grows from the leading edge so rows stay in line;
/// scroll views holding these rows pad their content (`glassRowInsets`) so the lift isn't clipped.
struct GlassRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Plate(configuration: configuration) }
    private struct Plate: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .padding(.horizontal, 28).padding(.vertical, 12)
                .glassSurface(focused ? .regular.tint(.white.opacity(0.22)).interactive() : .identity, in: Capsule())
                .opacity(enabled ? 1 : 0.5)
                .scaleEffect(configuration.isPressed ? 0.99 : focused ? 1.02 : 1, anchor: .leading)
                .animation(.easeOut(duration: 0.15), value: focused)
        }
    }
}
#endif

extension View {
    /// List-row buttons: the Liquid Glass row on tvOS, plain elsewhere.
    @ViewBuilder func glassRow() -> some View {
        #if os(tvOS)
        buttonStyle(GlassRowStyle())
        #else
        buttonStyle(.plain)
        #endif
    }
    /// Room around rows using `glassRow()` inside a scroll view, for the focused row's lift.
    @ViewBuilder func glassRowInsets() -> some View {
        #if os(tvOS)
        padding(.horizontal, 40).padding(.vertical, 24)
        #else
        self
        #endif
    }
}

extension View {
    @ViewBuilder func tvDefaultControls() -> some View {
        #if os(tvOS)
        buttonStyle(TVControlStyle())
        #else
        self
        #endif
    }
}

#if !os(tvOS)
#if os(iOS)
/// 44-point glass circles: `ContentControlStyle` ignores the border shape, so its "circles" were
/// capsules too wide for a phone's player bar.
private struct ChromeButtonStyle: ButtonStyle {
    var reach: CGFloat = 0
    @Environment(\.isEnabled) private var enabled
    @Environment(\.chromeGrouped) private var grouped
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline).foregroundStyle(.white)
            .frame(width: 44, height: 44)
            // In a button group the group's capsule is the glass; a pressed button lights up inside it.
            .background { if grouped { Circle().fill(.white.opacity(configuration.isPressed ? 0.2 : 0)) } }
            .glassSurface(grouped ? .identity : .regular.interactive(), in: Circle())
            .padding(reach)
            .contentShape(reach > 0 ? AnyShape(Rectangle()) : AnyShape(Circle()))
            .padding(-reach)
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.38)
    }
}
#endif

extension View {
    /// `glass` where the system draws Liquid Glass; otherwise, or when `glass` is nil, the flat `fill`. iPhones before
    /// iOS 26 keep the fill they had, with no material blur added.
    @ViewBuilder func glassOrFill(_ glass: GlassStyle?, _ fill: some ShapeStyle, in shape: some Shape) -> some View {
        if #available(macOS 26, iOS 26, *), LiquidGlassSupport.current, let glass {
            glassEffect(glass.glass, in: shape)
        } else {
            background(fill, in: shape)
        }
    }
}

private struct ContentControlStyle: ButtonStyle {
    var prominent: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @Environment(\.glassControls) private var glass
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(size == .large ? .body.weight(.semibold) : .subheadline.weight(.semibold))
            .foregroundStyle(prominent ? Brand.onAccent : Color.primary)
            .padding(.horizontal, size == .large ? 20 : 14)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            // Secondary fill is relative to the page so it stays visible on light and dark canvases.
            .glassOrFill(glass ? (prominent ? GlassStyle.regular.tint(Brand.accent).interactive() : .regular.interactive()) : nil,
                         prominent ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(Color.primary.opacity(0.08)), in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.38)
    }
}
#endif

extension Color {
    /// A colour that follows the current light/dark appearance.
    init(light: Color, dark: Color) {
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(dark) : NSColor(light)
        })
        #else
        self.init(uiColor: UIColor { traits in traits.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light) })
        #endif
    }
}
