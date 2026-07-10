import SwiftUI

/// Design tokens for the dark violet theme (from the "Coding Harness"
/// redesign mockup). One source of truth: surfaces are near-black with a
/// blue-violet cast, violet glow marks active/streaming state, green means
/// success/connected, amber means modified. All type is monospaced —
/// SF Mono via `.monospaced` design, standing in for the mockup's
/// JetBrains Mono without bundling font files.
public enum MHTheme {
    // MARK: Surfaces
    /// Main window / transcript background.
    public static let windowBase = Color(mhHex: 0x0A0A0F)
    /// Sidebar and inspector panels.
    public static let panel = Color(mhHex: 0x0D0D13)
    /// Composer strip behind the input row.
    public static let composerStrip = Color(mhHex: 0x0C0C12)
    /// Code blocks and pre-formatted runs.
    public static let codeBlock = Color(mhHex: 0x0F0F17)
    /// Text input field fill.
    public static let inputField = Color(mhHex: 0x10101A)

    // MARK: Text
    public static let textTitle = Color(mhHex: 0xF4F4FA)
    public static let textStrong = Color(mhHex: 0xF0F0F6)
    public static let textBody = Color(mhHex: 0xC9C9D4)
    public static let textSecondary = Color(mhHex: 0xB8B8C4)
    public static let textMuted = Color(mhHex: 0x8A8A99)
    public static let textFaint = Color(mhHex: 0x66666F)
    public static let textDim = Color(mhHex: 0x55555F)
    public static let textGhost = Color(mhHex: 0x44444E)

    // MARK: Accent (violet)
    public static let accent = Color(mhHex: 0xA78BFA)
    public static let accentBright = Color(mhHex: 0xC4B0FF)
    public static let accentDeep = Color(mhHex: 0x6D5AE0)
    public static let accentButtonText = Color(mhHex: 0xE4DAFF)
    public static let accentActiveTitle = Color(mhHex: 0xF2EEFF)

    // MARK: Semantic
    public static let green = Color(mhHex: 0x4ADE80)
    public static let greenSoft = Color(mhHex: 0x7DD3A8)
    public static let amber = Color(mhHex: 0xFBBF24)
    public static let red = Color(mhHex: 0xFF5F57)
    /// Base tint for code text.
    public static let codeText = Color(mhHex: 0xB8C4E8)

    // MARK: Lines & fills
    public static let hairline = Color.white.opacity(0.06)
    public static let hairlineStrong = Color.white.opacity(0.08)
    public static let hoverFill = Color.white.opacity(0.04)
    public static let chipFill = Color.white.opacity(0.04)
    public static let inlineCodeFill = Color.white.opacity(0.05)

    // MARK: Type
    public static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Color {
    /// `Color(mhHex: 0xA78BFA)` — sRGB, full opacity.
    public init(mhHex value: UInt32) {
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }
}

/// Tiny status dot with an outer glow; pulses while `active`.
/// Used for streaming workspaces, the sidecar health indicator, and the
/// model chip's connection dot.
public struct MHGlowDot: View {
    let color: Color
    let active: Bool
    @State private var dimmed = false

    public init(color: Color, active: Bool = false) {
        self.color = color
        self.active = active
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .shadow(color: color.opacity(0.7), radius: 4)
            .opacity(dimmed ? 0.35 : 1)
            .onAppear { startPulseIfNeeded() }
            .onChange(of: active) { _, _ in startPulseIfNeeded() }
    }

    private func startPulseIfNeeded() {
        guard active else {
            withAnimation(.easeInOut(duration: 0.2)) { dimmed = false }
            return
        }
        withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) {
            dimmed = true
        }
    }
}

/// Uppercase, letterspaced micro-header used for sidebar/inspector sections
/// ("IN PROGRESS", "UNCOMMITTED", …).
public struct MHSectionHeader: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text.uppercased())
            .font(MHTheme.mono(10, .medium))
            .tracking(1.3)
            .foregroundStyle(MHTheme.textDim)
    }
}

/// Square status badge for file rows: "M" (modified, amber), "✓"
/// (committed, green), "U" (untracked, violet)…
public struct MHStatusBadge: View {
    let symbol: String
    let color: Color
    public init(_ symbol: String, color: Color) {
        self.symbol = symbol
        self.color = color
    }
    public var body: some View {
        Text(symbol)
            .font(MHTheme.mono(9, .bold))
            .foregroundStyle(color)
            .frame(width: 16, height: 16)
            .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(color.opacity(0.35), lineWidth: 1)
            )
    }
}

/// The violet status pill from the workspace header ("IN PROGRESS").
public struct MHStatusPill: View {
    let label: String
    let active: Bool
    public init(_ label: String, active: Bool = true) {
        self.label = label
        self.active = active
    }
    public var body: some View {
        HStack(spacing: 6) {
            MHGlowDot(color: MHTheme.accent, active: active)
                .scaleEffect(0.85)
            Text(label.uppercased())
                .font(MHTheme.mono(10, .semibold))
                .tracking(0.8)
        }
        .foregroundStyle(MHTheme.accent)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(MHTheme.accent.opacity(0.1), in: Capsule())
        .overlay(Capsule().strokeBorder(MHTheme.accent.opacity(0.3), lineWidth: 1))
        .shadow(color: MHTheme.accent.opacity(0.25), radius: 7)
    }
}
