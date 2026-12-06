import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var bridge: Bridge
    @State private var picking = false

    private func sizeText(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(bridge.connected ? Color.green : Color.orange)
                        .frame(width: 12, height: 12)
                    Text(bridge.status).font(.subheadline)
                    Spacer()
                }
                .padding(12)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(12)

                if bridge.files.isEmpty {
                    Spacer()
                    Text("Plug the iPhone into the PS4, start Lunyx Bridge on the PS4,\nthen add the files you want to send.")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    List {
                        ForEach(bridge.files) { f in
                            HStack {
                                Text(f.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(sizeText(f.size)).font(.caption).foregroundColor(.secondary)
                            }
                        }
                        .onDelete { offsets in bridge.remove(at: offsets) }
                    }
                    .listStyle(.plain)
                }

                if bridge.sending {
                    VStack(spacing: 6) {
                        ProgressView(value: bridge.progress)
                        Text(bridge.currentName).font(.caption).lineLimit(1)
                        Button("Cancel", role: .destructive) { bridge.cancel() }
                    }
                } else if !bridge.summary.isEmpty {
                    Text(bridge.summary).font(.footnote).foregroundColor(.secondary)
                }

                HStack(spacing: 12) {
                    Button { picking = true } label: { Label("Add files", systemImage: "plus") }
                        .buttonStyle(.bordered)
                        .disabled(bridge.sending)
                    Button { bridge.sendBatch() } label: { Label("Send to PS4", systemImage: "arrow.up.circle.fill") }
                        .buttonStyle(.borderedProminent)
                        .disabled(!bridge.connected || bridge.files.isEmpty || bridge.sending)
                }

                Text("Keep this app open and the iPhone unlocked while connected.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding()
            .navigationTitle("Lunyx Bridge")
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: [UTType.item],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { bridge.add(urls: urls) }
        }
        .onAppear {
            bridge.start()
            UIApplication.shared.isIdleTimerDisabled = true   // screen must stay on and unlocked
        }
    }
}
