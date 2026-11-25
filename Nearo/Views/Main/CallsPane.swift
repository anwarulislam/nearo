import SwiftUI

struct CallsPane: View {
    let device: DeviceViewModel

    var body: some View {
        GlassPage("Calls", subtitle: "Calls received by Nearo while \(device.name) is connected.") {
            if device.calls.isEmpty {
                ContentUnavailableView {
                    WorkspaceLabel("No calls yet", .call)
                } description: {
                    Text("Enable call notifications and grant KDE Connect phone and call log permissions on your phone.")
                }
                .frame(maxWidth: .infinity).workspaceCard()
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(device.calls) { call in
                        let caller = call.caller(in: device.contacts)
                        HStack(spacing: 12) {
                            WorkspaceIcon.call.view(19)
                                .foregroundStyle(call.kind == .missed ? Color.red : Color.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(caller).font(.body.weight(.semibold)).foregroundStyle(.primary)
                                if let number = call.number, number != caller {
                                    Text("\(call.kind.label) · \(number)")
                                } else {
                                    Text(call.kind.label)
                                }
                            }
                            .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Text(call.date, format: .dateTime.year().month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .textSelection(.enabled)
                        .padding(12).workspaceCard()
                    }
                }
            }
        }
    }
}
