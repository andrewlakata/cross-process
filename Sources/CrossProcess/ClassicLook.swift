import SwiftUI

/// The look macOS drew before Liquid Glass (macOS 14 and 15): its grouped
/// forms leave wider margins and bigger gaps between sections, so the panels
/// are tightened there to the density they have on macOS 26 and later.
enum ClassicLook {
    /// CROSSPROCESS_CLASSIC_LOOK=1 turns it on anywhere, for trying it on a
    /// newer macOS with a build stamped for an older SDK (which macOS then
    /// draws in its old look).
    static let isOn: Bool = {
        if ProcessInfo.processInfo.environment["CROSSPROCESS_CLASSIC_LOOK"] == "1" { return true }
        if #available(macOS 26, *) { return false }
        return true
    }()
}

extension View {
    /// A grouped form's section heading, as close to the sections around it
    /// as on macOS 26.
    @ViewBuilder func classicSectionHeader() -> some View {
        if ClassicLook.isOn {
            self.padding(.top, -10).padding(.bottom, -4)
        } else {
            self
        }
    }
}

/// A form section under a plain title, as `Section("Title")` makes one, its
/// title placed as `classicSectionHeader` places it.
struct TitledSection<Content: View>: View {
    private let title: Text
    private let content: Content

    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        title = Text(titleKey)
        self.content = content()
    }

    init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.content = content()
    }

    var body: some View {
        Section {
            content
        } header: {
            title.classicSectionHeader()
        }
    }
}

extension View {
    /// The main button of a screen. macOS 26 and later draw it as their own
    /// prominent button; the old look draws it as light text on gray,
    /// because its prominent button in the app's gray accent is dark gray
    /// with black text.
    @ViewBuilder func prominentButton() -> some View {
        if ClassicLook.isOn {
            self.buttonStyle(ClassicProminentButtonStyle())
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }
}

/// Light text on a gray rounded button, the old look's shape, whatever the
/// accent colour and whether the window is active or not.
struct ClassicProminentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.controlSize) private var controlSize

        var body: some View {
            let large = controlSize == .large || controlSize == .extraLarge
            configuration.label
                .font(.system(size: large ? 13 : NSFont.systemFontSize(for: .regular)))
                .foregroundStyle(Color.white.opacity(isEnabled ? 1 : 0.4))
                .padding(.horizontal, large ? 14 : 10)
                .frame(minHeight: large ? 28 : 22)
                .background(RoundedRectangle(cornerRadius: large ? 7 : 6, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.32 : isEnabled ? 0.22 : 0.1)))
                .contentShape(RoundedRectangle(cornerRadius: large ? 7 : 6, style: .continuous))
        }
    }
}
