import SwiftUI

extension Color {
    init(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        let r, g, b: Double
        if s.count == 6 {
            r = Double((v >> 16) & 0xFF) / 255.0
            g = Double((v >> 8) & 0xFF) / 255.0
            b = Double(v & 0xFF) / 255.0
        } else {
            r = 0; g = 0; b = 0
        }
        self.init(red: r, green: g, blue: b)
    }
}

enum Palette {
    static let bg = Color(hex: "#F1F5F9")
    static let surface = Color(hex: "#F8FAFC")
    static let card = Color.white
    static let border = Color(hex: "#E2E8F0")
    static let divider = Color(hex: "#F1F5F9")
    static let textPrimary = Color(hex: "#0F172A")
    static let textSecondary = Color(hex: "#64748B")
    static let textMuted = Color(hex: "#94A3B8")
    static let textBody = Color(hex: "#334155")
    static let blue = Color(hex: "#2563EB")
    static let blueDark = Color(hex: "#1D4ED8")
    static let blueSoft = Color(hex: "#EFF6FF")
    static let blueSoft2 = Color(hex: "#DBEAFE")
    static let blueInk = Color(hex: "#1E3A8A")
    static let green = Color(hex: "#16A34A")
    static let greenDark = Color(hex: "#15803D")
    static let greenSoft = Color(hex: "#DCFCE7")
    static let greenBg = Color(hex: "#F0FDF4")
    static let red = Color(hex: "#DC2626")
    static let amber = Color(hex: "#D97706")
    static let amberDark = Color(hex: "#92400E")
    static let amberSoft = Color(hex: "#FEF3C7")
    static let orange = Color(hex: "#C2410C")
    static let slateSoft = Color(hex: "#E2E8F0")
    static let headerTop = Color(hex: "#0F172A")
    static let headerBottom = Color(hex: "#1E293B")
}

struct CardBackground: ViewModifier {
    var radius: CGFloat = 16
    var fill: Color = Palette.card
    var stroke: Color = Palette.border
    var padding: CGFloat = 14

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(stroke, lineWidth: 1)
            )
    }
}

extension View {
    func cardStyle(radius: CGFloat = 16, fill: Color = Palette.card, stroke: Color = Palette.border, padding: CGFloat = 14) -> some View {
        modifier(CardBackground(radius: radius, fill: fill, stroke: stroke, padding: padding))
    }

    func pillStyle(_ bg: Color, _ fg: Color, size: CGFloat = 11, radius: CGFloat = 8, hPad: CGFloat = 8, vPad: CGFloat = 3) -> some View {
        self
            .font(.system(size: size, weight: .bold))
            .foregroundColor(fg)
            .padding(.horizontal, hPad)
            .padding(.vertical, vPad)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(bg))
    }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 14.5, weight: .bold))
            .foregroundColor(Palette.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var bg: Color
    var fg: Color = .white
    var radius: CGFloat = 10
    var height: CGFloat? = 44

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundColor(fg)
            .frame(maxWidth: .infinity)
            .frame(minHeight: height)
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(bg.opacity(configuration.isPressed ? 0.75 : 1)))
    }
}

struct ExitCardView: View {
    let title: String
    let subtitle: String
    var badgeText: String? = nil
    var badgeBg: Color = Palette.slateSoft
    var badgeFg: Color = Palette.textSecondary
    var selected: Bool = false
    var enabled: Bool = true
    var action: (() -> Void)? = nil

    var body: some View {
        Button(action: { action?() }) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(enabled ? Palette.textPrimary : Palette.textSecondary)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Text("✓ 当前")
                        .pillStyle(Palette.blueSoft2, Palette.blueDark, size: 11)
                } else if let badgeText {
                    Text(badgeText)
                        .pillStyle(badgeBg, badgeFg, size: 11)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        !enabled ? Color(hex: "#F1F5F9").opacity(0.65)
                            : (selected ? Palette.blueSoft : Color.white)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? Palette.blue : Palette.border, lineWidth: selected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

struct SettingsMenuRow: View {
    let title: String
    let subtitle: String
    var subtitleColor: Color = Palette.textSecondary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(Palette.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(subtitleColor)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("›")
                    .font(.system(size: 18))
                    .foregroundColor(Palette.textMuted)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ToastBanner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .lineLimit(5)
            .truncationMode(.tail)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(hex: "#0F172A").opacity(0.92))
            )
    }
}

struct DividerLine: View {
    var color: Color = Palette.divider
    var body: some View {
        Rectangle().fill(color).frame(height: 1)
    }
}

struct MetaRow: View {
    let label: String
    let value: String
    var valueColor: Color = Palette.textPrimary
    var mono: Bool = false
    var onTap: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(Palette.textSecondary)
                .frame(width: 76, alignment: .leading)
            Text(value)
                .font(.system(size: 12.5, weight: .regular, design: mono ? .monospaced : .default))
                .foregroundColor(valueColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 4)
        .contentShape(Rectangle())
        .onTapGesture { onTap?() }
    }
}
