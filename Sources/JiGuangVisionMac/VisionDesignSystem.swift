import AppKit
import SwiftUI

enum VisionDesign {
    static let contentMaxWidth: CGFloat = 1180
    static let sectionSpacing: CGFloat = 20
    static let panelRadius: CGFloat = 20
    static let compactRadius: CGFloat = 12
    static let accent = Color.accentColor
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let insetSurface = Color(nsColor: .textBackgroundColor)
    static let separator = Color(nsColor: .separatorColor)
    static let controlLabel = Color(nsColor: .labelColor)

    static var supportsLiquidGlass: Bool {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) { return true }
#endif
        return false
    }
}

enum VisionSurfaceLevel {
    case primary
    case inset
}

private struct VisionSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @VisionAccessibility private var accessibility
#if compiler(>=6.2)
    @Environment(\.appearsActive) private var appearsActive
#else
    @Environment(\.controlActiveState) private var controlActiveState
#endif

    let level: VisionSurfaceLevel
    let cornerRadius: CGFloat

    private var fill: Color {
        switch level {
        case .primary:
            return VisionDesign.surface
        case .inset:
            return VisionDesign.insetSurface
        }
    }

    private var separatorOpacity: Double {
        if accessibility.emphasizesBoundaries || accessibility.reduceTransparency {
            return 1
        }
        if accessibility.floatsControlsOnGlass { return 0 }
        guard windowAppearsActive else {
            return colorScheme == .dark ? 0.28 : 0.18
        }
        return colorScheme == .dark ? 0.36 : 0.22
    }

    private var separatorLineWidth: CGFloat {
        accessibility.emphasizesBoundaries ? 1.5 : 1
    }

    private var shadowOpacity: Double {
        guard level == .primary,
              !accessibility.floatsControlsOnGlass,
              windowAppearsActive,
              !accessibility.increasedContrast,
              !accessibility.reduceTransparency else {
            return 0
        }
        return colorScheme == .dark ? 0.09 : 0.025
    }

    private var windowAppearsActive: Bool {
#if compiler(>=6.2)
        appearsActive
#else
        controlActiveState == .key
#endif
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if accessibility.increasedContrast || accessibility.reduceTransparency {
                    shape.fill(fill)
                } else if accessibility.floatsControlsOnGlass, #available(macOS 14.0, *) {
                    // Liquid Glass belongs to the control layer; content
                    // groups use the flat grouped fill of native forms.
                    shape.fill(Color(nsColor: .quaternarySystemFill))
                } else {
                    switch level {
                    case .primary:
                        shape.fill(.regularMaterial)
                    case .inset:
                        shape.fill(.thickMaterial)
                    }
                }
            }
            .overlay {
                shape.stroke(
                    VisionDesign.separator.opacity(separatorOpacity),
                    lineWidth: separatorLineWidth
                )
            }
            .shadow(
                color: Color.black.opacity(shadowOpacity),
                radius: 10,
                y: 3
            )
    }
}


private struct VisionInlineActionModifier: ViewModifier {
    @VisionAccessibility private var accessibility

    @ViewBuilder
    func body(content: Content) -> some View {
        if accessibility.showBorders {
            content
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
        } else {
            content
                .buttonStyle(.borderless)
                .controlSize(.small)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
        }
    }
}

private struct VisionIconButtonModifier: ViewModifier {
    @VisionAccessibility private var accessibility

    @ViewBuilder
    func body(content: Content) -> some View {
        if accessibility.showBorders {
            content.buttonStyle(.bordered)
        } else {
            content.buttonStyle(.borderless)
        }
    }
}


struct VisionGlassEffectGroup<Content: View>: View {
    @VisionAccessibility private var accessibility

    private let spacing: CGFloat?
    private let content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *), !accessibility.reduceTransparency {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
#else
        content
#endif
    }
}

/// Controls that float above the workspace content (the action bar and the
/// preview header) use Liquid Glass on macOS 26 and later, shaped concentric
/// with the window corners. Earlier systems and Reduce Transparency keep the
/// established opaque bar treatment supplied by the caller.
private struct VisionFloatingGlassModifier<Fallback: View>: ViewModifier {
    @VisionAccessibility private var accessibility

    let shape: VisionFloatingGlassShape
    let padded: Bool
    let fallback: (AnyView) -> Fallback

    @ViewBuilder
    func body(content: Content) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *), accessibility.floatsControlsOnGlass {
            switch shape {
            case .bar:
                // With the caller's 8 pt margin this matches the opaque bar's
                // 24 pt of vertical padding, so compact windows keep their space.
                content
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .rect(corners: .concentric(minimum: .fixed(14)), isUniform: true))
            case .capsule:
                content
                    .padding(.horizontal, padded ? 14 : 0)
                    .padding(.vertical, padded ? 6 : 0)
                    .glassEffect(.regular, in: .capsule)
            }
        } else {
            fallback(AnyView(content))
        }
#else
        fallback(AnyView(content))
#endif
    }
}

enum VisionFloatingGlassShape {
    case bar
    case capsule
}

private struct VisionFloatingGlassMarginModifier: ViewModifier {
    @VisionAccessibility private var accessibility

    let edges: Edge.Set
    let length: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *), accessibility.floatsControlsOnGlass {
            content.padding(edges, length)
        } else {
            content
        }
#else
        content
#endif
    }
}

extension View {
    /// Liquid Glass for floating controls when available; otherwise `fallback`.
    func visionFloatingGlass<Fallback: View>(
        _ shape: VisionFloatingGlassShape,
        padded: Bool = true,
        @ViewBuilder fallback: @escaping (AnyView) -> Fallback
    ) -> some View {
        modifier(VisionFloatingGlassModifier(shape: shape, padded: padded, fallback: fallback))
    }

    /// Inset around floating glass so it reads as a layer above the content;
    /// the opaque fallback bars stay edge to edge.
    func visionFloatingGlassMargin(_ edges: Edge.Set, _ length: CGFloat) -> some View {
        modifier(VisionFloatingGlassMarginModifier(edges: edges, length: length))
    }

    @ViewBuilder
    func visionAllowsAppTermination() -> some View {
#if compiler(>=6.1)
        if #available(macOS 15.4, *) {
            presentationPreventsAppTermination(false)
        } else {
            self
        }
#else
        self
#endif
    }

    func visionSurface(
        _ level: VisionSurfaceLevel = .primary,
        cornerRadius: CGFloat = VisionDesign.panelRadius
    ) -> some View {
        modifier(VisionSurfaceModifier(level: level, cornerRadius: cornerRadius))
    }

    @ViewBuilder
    func visionPrimaryButtonStyle() -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
#else
        buttonStyle(.borderedProminent)
#endif
    }

    @ViewBuilder
    func visionSecondaryButtonStyle() -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
#else
        buttonStyle(.bordered)
#endif
    }


    func visionInlineActionStyle() -> some View {
        modifier(VisionInlineActionModifier())
    }

    func visionIconButtonStyle() -> some View {
        modifier(VisionIconButtonModifier())
    }
}
