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

extension View {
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
