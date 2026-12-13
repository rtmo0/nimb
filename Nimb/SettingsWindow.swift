import SwiftUI

/// The panes of the Settings window, in toolbar order.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, protection, websites, search, media, ai, updates, backup, advanced

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .general: return "General"
        case .protection: return "Protection"
        case .websites: return "Websites"
        case .search: return "Search"
        case .media: return "Media"
        case .ai: return "AI"
        case .updates: return "Updates"
        case .backup: return "Backup"
        case .advanced: return "Advanced"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .protection: return "shield.lefthalf.filled"
        case .websites: return "globe"
        case .search: return "magnifyingglass"
        case .media: return "music.note"
        case .ai: return "sparkles"
        case .updates: return "arrow.triangle.2.circlepath"
        case .backup: return "externaldrive"
        case .advanced: return "gearshape.2"
        }
    }
}

/// Which pane the Settings window shows, and any sheet a deep link asked for.
/// It outlives the window, so a request made before the window opens still lands.
@MainActor
final class SettingsRouter: ObservableObject {
    static let shared = SettingsRouter()

    @Published var pane: SettingsPane = .general
    @Published var siteOverridesRequest: SiteOverridesRequest?

    struct SiteOverridesRequest: Identifiable, Equatable {
        let id = UUID()
        let host: String?
    }

    func showSiteOverrides(host: String?) {
        pane = .websites
        siteOverridesRequest = SiteOverridesRequest(host: host)
    }
}

/// Safari's settings layout: a column of right-aligned labels ending in a colon,
/// with the controls lined up to their right.
struct SettingsPaneLayout<Content: View>: View {
    static var labelWidth: CGFloat { 170 }
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            content
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .frame(width: 700, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsRow<Content: View>: View {
    let label: LocalizedStringKey?
    @ViewBuilder let content: Content

    init(_ label: LocalizedStringKey?, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if let label {
                    Text(label) + Text(verbatim: ":")
                } else {
                    Text(verbatim: "")
                }
            }
            .frame(width: SettingsPaneLayout<EmptyView>.labelWidth, alignment: .trailing)

            VStack(alignment: .leading, spacing: 6) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A checkbox with an optional footnote under its title, indented to the title.
struct SettingsCheckbox: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool
    var note: Text? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(title, isOn: $isOn)
                .toggleStyle(.checkbox)
            if let note {
                SettingsNote(note)
                    .padding(.leading, 20)
            }
        }
    }
}

/// Small gray explanatory text.
struct SettingsNote: View {
    let text: Text

    init(_ text: Text) { self.text = text }
    init(_ key: LocalizedStringKey) { self.text = Text(key) }

    var body: some View {
        text
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A thin rule between groups of rows, as Safari draws.
struct SettingsDivider: View {
    var body: some View {
        Divider().padding(.vertical, 4)
    }
}

/// A page that used to be pushed inside Settings, shown as a sheet with Done.
struct SettingsSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @ViewBuilder let content: Content

    var body: some View {
        CompatibleNavigationStack {
            content
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 480, idealHeight: 620)
    }
}

/// Shows each pane's name under its icon, as Safari's settings do; the
/// settings toolbar otherwise comes up with icons alone.
struct SettingsToolbarLabels: NSViewRepresentable {
    /// Passed so the toolbar is set again on every pane switch, which resets it.
    let pane: SettingsPane

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Probe)?.apply() }

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            DispatchQueue.main.async { [weak self] in
                guard let toolbar = self?.window?.toolbar else { return }
                if toolbar.displayMode != .iconAndLabel { toolbar.displayMode = .iconAndLabel }
                toolbar.allowsUserCustomization = false
            }
        }
    }
}
