import SwiftUI

extension EnvironmentValues {
    @Entry var isCompactWorkspace = false
}

/// Template vectors from the Nearo interface draft, in its original 24-point grid.
enum WorkspaceIcon: String {
    case nearby, sidebar, phone, home, message, image, users, bell, folder, terminal
    case settings, plus, check, chevron, wifi, battery, signal, ring, clipboard, send
    case upload, download, drive, shield, search, refresh, edit, more, close, call
    case file, moon, lock, trash, grid, monitor, volume, sun, plane

    func view(_ size: CGFloat = 17) -> some View {
        Image("nr-" + rawValue)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

enum WorkspaceColor {
    static let background = adaptive(0xffffff, 0x252527)
    static let sidebar = adaptive(0xf0f0f2, 0x2d2d30)
    static let toolbar = adaptive(0xfafafa, 0x2b2b2d)
    static let panel = adaptive(0xf6f6f7, 0x303033)
    static let field = adaptive(0xf4f4f5, 0x373739)
    static let blue = adaptive(0x007aff, 0x409cff)
    static let selection = adaptive(0x007aff, 0x0a66ce)
    static let green = adaptive(0x259b42, 0x32d74b)
    static let hairline = Color.primary.opacity(0.08)

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
}

extension View {
    func workspaceCard(radius: CGFloat = 10) -> some View {
        background(WorkspaceColor.panel, in: .rect(cornerRadius: radius))
            .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(WorkspaceColor.hairline) }
    }

    func workspaceListRow(selected: Bool) -> some View {
        padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .background(selected ? WorkspaceColor.selection : .clear, in: .rect(cornerRadius: 7))
            .modifier(SelectedRowAppearance(selected: selected))
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    }

    func workspaceField() -> some View {
        background(WorkspaceColor.field, in: .rect(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(WorkspaceColor.hairline) }
    }
}

private struct SelectedRowAppearance: ViewModifier {
    let selected: Bool
    @Environment(\.colorScheme) private var appearance

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, selected ? .dark : appearance)
    }
}

struct WorkspaceIconButton: View {
    let title: String
    let icon: WorkspaceIcon
    var size: CGFloat = 19
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            icon.view(size).frame(width: 30, height: 28).contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(title)
        .help(title)
    }
}

struct ConnectionDot: View {
    let connected: Bool
    var body: some View {
        Circle().fill(connected ? WorkspaceColor.green : .gray)
            .frame(width: 6, height: 6)
            .accessibilityHidden(true)
    }
}

struct WorkspaceLabel: View {
    let title: String
    let icon: WorkspaceIcon

    init(_ title: String, _ icon: WorkspaceIcon) {
        self.title = title
        self.icon = icon
    }

    var body: some View {
        HStack(spacing: 5) { icon.view(14); Text(title) }
    }
}

struct WorkspaceSplit<ListContent: View, Detail: View>: View {
    @ViewBuilder var list: ListContent
    @ViewBuilder var detail: Detail

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                list.frame(width: geometry.size.width < 900 ? 240 : 278)
                    .background(WorkspaceColor.toolbar)
                Divider()
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct WorkspaceSearch: View {
    let placeholder: String
    @Binding var query: String

    var body: some View {
        HStack(spacing: 6) {
            WorkspaceIcon.search.view(14)
            TextField(placeholder, text: $query).textFieldStyle(.plain)
                .foregroundStyle(.primary)
            if !query.isEmpty {
                Button { query = "" } label: { WorkspaceIcon.close.view(12) }
                    .buttonStyle(.borderless).accessibilityLabel("Clear search")
            }
        }
        .foregroundStyle(.secondary).padding(.horizontal, 8).frame(height: 29)
        .workspaceField()
    }
}

struct WorkspaceBrand: View {
    var size: CGFloat = 26
    var body: some View {
        WorkspaceIcon.nearby.view(size * 0.7).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [Color(red: 0.44, green: 0.73, blue: 1),
                                                 Color(red: 0, green: 0.48, blue: 1),
                                                 Color(red: 0, green: 0.38, blue: 0.84)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: .rect(cornerRadius: size * 0.27))
            .accessibilityHidden(true)
    }
}

struct ClipboardSheet: View {
    let device: DeviceViewModel
    @State private var couldNotSend = false
    @State private var text = NSPasteboard.general.string(forType: .string) ?? ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Share clipboard").font(.title3.weight(.semibold))
            Text("Send text from your Mac to " + device.name + ".").foregroundStyle(.secondary)
            TextEditor(text: $text).font(.body)
                .scrollContentBackground(.hidden)
                .padding(7).workspaceField().frame(height: 100)
                .accessibilityLabel("Text to share")
            if couldNotSend {
                Text("Check the connection and enable Share clipboard in Device Settings.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Send to phone") {
                    if device.shareClipboardText(text) { dismiss() } else { couldNotSend = true }
                }.keyboardShortcut(.defaultAction).disabled(text.isEmpty || !device.isConnected)
            }
        }
        .padding(21).frame(width: 400)
    }
}
