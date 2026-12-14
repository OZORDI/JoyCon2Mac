import SwiftUI

// MARK: - Liquid Glass adoption rules
//
// This file is the app's whole design vocabulary. It follows Apple's
// "Adopting Liquid Glass" guide and the HIG Materials page:
//
//   1. Liquid Glass is the *navigation and control* layer that floats above
//      content. The sidebar and toolbar get it from the system for free
//      (NavigationSplitView + .toolbar) — we never paint our own glass or
//      backgrounds behind them.
//   2. The *content* layer (cards, telemetry, forms) never uses glass. It
//      uses quiet standard fills so the glass above it has something calm
//      to sit on.
//   3. Custom glass is reserved for the few controls that genuinely float
//      over content (`floatingGlass`, `glassButton`). Nearby glass shapes
//      share one `GlassGroup`, because glass cannot sample other glass.
//   4. Never glass on glass, and never a glass control inside a glass panel.
//   5. Nested shapes step their corner radius down from their container.
//
// Everything degrades to standard materials before macOS 26.

enum Layout {
    static let pagePadding: CGFloat = 20
    static let pageMaxWidth: CGFloat = 940
    static let sectionSpacing: CGFloat = 16
    static let cardPadding: CGFloat = 16
    static let cardRadius: CGFloat = 18
    static let wellRadius: CGFloat = 10
}

// MARK: - Content layer

/// Scrolling detail pane. Content scrolls underneath the glass toolbar, which
/// supplies its own scroll-edge effect, so the page draws no background.
struct DetailPage<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                content
            }
            .frame(maxWidth: Layout.pageMaxWidth, alignment: .leading)
            .padding(Layout.pagePadding)
            .frame(maxWidth: .infinity)
        }
    }
}

/// A content-layer surface. Deliberately *not* glass: a soft neutral fill in
/// the same family as a grouped Form section.
struct Card<Accessory: View, Content: View>: View {
    private let title: String?
    private let systemImage: String?
    private let accessory: Accessory
    private let content: Content

    init(_ title: String? = nil,
         systemImage: String? = nil,
         @ViewBuilder accessory: () -> Accessory,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.accessory = accessory()
        self.content = content()
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Layout.cardRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                HStack(alignment: .center, spacing: 8) {
                    Group {
                        if let systemImage {
                            Label(title, systemImage: systemImage)
                        } else {
                            Text(title)
                        }
                    }
                    .font(.headline)

                    Spacer(minLength: 12)
                    accessory
                }
            }
            content
        }
        .padding(Layout.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: shape)
        .containerShape(shape)
    }
}

extension Card where Accessory == EmptyView {
    init(_ title: String? = nil,
         systemImage: String? = nil,
         @ViewBuilder content: () -> Content) {
        self.init(title, systemImage: systemImage, accessory: { EmptyView() }, content: content)
    }
}

extension View {
    /// Recessed area inside a `Card` (a stage, a hex dump, a test surface).
    /// The radius is the card's radius stepped down by roughly the card's
    /// padding, so the two curves read as nested rather than unrelated.
    func well() -> some View {
        background(Color.primary.opacity(0.05),
                   in: RoundedRectangle(cornerRadius: Layout.wellRadius, style: .continuous))
    }
}

/// Small status capsule for the content layer: a tinted fill, never glass.
struct StatusBadge: View {
    let title: String
    let color: Color
    var systemImage: String?

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(color)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
            }
            Text(title)
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
    }
}

/// Full-pane placeholder using the system's unavailable-content layout.
struct EmptyState<Actions: View>: View {
    let title: String
    let systemImage: String
    var message: String?
    private let actions: Actions

    init(_ title: String,
         systemImage: String,
         message: String? = nil,
         @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.systemImage = systemImage
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        Group {
            if #available(macOS 14.0, *) {
                ContentUnavailableView {
                    Label(title, systemImage: systemImage)
                } description: {
                    if let message {
                        Text(message)
                    }
                } actions: {
                    actions
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: systemImage)
                        .font(.system(size: 44, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(title)
                        .font(.title3.weight(.semibold))
                    if let message {
                        Text(message)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    actions
                }
                .padding(40)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EmptyState where Actions == EmptyView {
    init(_ title: String, systemImage: String, message: String? = nil) {
        self.init(title, systemImage: systemImage, message: message, actions: { EmptyView() })
    }
}

// MARK: - Control layer (floating glass)

extension View {
    /// Liquid Glass for a control that floats above content. Use sparingly,
    /// and never inside another glass surface.
    @ViewBuilder
    func floatingGlass(in shape: some Shape = Capsule(), interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            background {
                shape
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            }
        }
    }

    /// System glass button for a floating control, as a capsule so it matches
    /// the `floatingGlass` shapes beside it. Content-layer buttons keep the
    /// standard bordered styles instead.
    @ViewBuilder
    func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent).buttonBorderShape(.capsule)
            } else {
                buttonStyle(.glass).buttonBorderShape(.capsule)
            }
        } else if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }
}

/// Groups neighbouring glass shapes so they render (and blend) as one pass.
struct GlassGroup<Content: View>: View {
    private let spacing: CGFloat?
    private let content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

// MARK: - Toolbar

/// Splits toolbar items into separate glass groups (macOS 26+).
struct ToolbarGroupSpacer: ToolbarContent {
    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed)
        }
    }
}

/// Icon and title for a toolbar button, with room on both sides so the
/// glass capsule does not hug the text. Every titled toolbar button uses it,
/// so the two groups in the toolbar have the same proportions.
struct ToolbarButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon
                .imageScale(.medium)
                .frame(minWidth: 16)
            configuration.title
        }
        .padding(.horizontal, 8)
    }
}

extension LabelStyle where Self == ToolbarButtonLabelStyle {
    static var toolbarButton: ToolbarButtonLabelStyle { ToolbarButtonLabelStyle() }
}

// MARK: - Pane activity

private struct IsActivePaneKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False while a pane is kept alive but hidden behind another one (see
    /// MainWindow). A hidden pane must not contribute toolbar items or keep
    /// doing work that only makes sense on screen.
    var isActivePane: Bool {
        get { self[IsActivePaneKey.self] }
        set { self[IsActivePaneKey.self] = newValue }
    }
}

// MARK: - Helpers

/// Rebuilds `content` only when `key` changes.
///
/// A pane that observes the 30 Hz controller store has its `body` re-run on
/// every sample. Wrapping a section in `Memo(...).equatable()` with the values
/// that section actually draws lets SwiftUI skip it, and its whole subtree,
/// when those values are the same as last time. Anything the section reads
/// (state, preferences, published flags) must be part of the key.
struct Memo<Content: View>: View, Equatable {
    let key: [AnyHashable]
    private let content: () -> Content

    init(_ key: [AnyHashable], @ViewBuilder content: @escaping () -> Content) {
        self.key = key
        self.content = content
    }

    static func == (lhs: Memo, rhs: Memo) -> Bool {
        lhs.key == rhs.key
    }

    var body: some View {
        content()
    }
}

extension Binding where Value == Double {
    /// Snaps writes to `step` without asking `Slider` to draw a tick per step.
    func snapped(to step: Double) -> Binding<Double> {
        Binding(
            get: { wrappedValue },
            set: { wrappedValue = ($0 / step).rounded() * step }
        )
    }
}
