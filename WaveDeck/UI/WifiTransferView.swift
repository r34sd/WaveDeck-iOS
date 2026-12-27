import SwiftUI
import UIKit

struct WifiTransferButton: View {
    @Environment(\.palette) private var palette
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Label("Add over Wi-Fi", systemImage: "wifi").font(.body(16)).foregroundStyle(palette.wave)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(palette.waveSoft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $open) { WifiTransferView().environment(\.palette, palette).tint(palette.accent) }
    }
}

private struct WifiTransferView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: Player
    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var transfer = WifiTransfer()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch transfer.state {
                    case .starting: ProgressView().frame(maxWidth: .infinity)
                    case .failed(let message):
                        Text(message).font(.body(17)).foregroundStyle(palette.text)
                        Button("Try again", action: start).font(.body(16)).frame(minHeight: 44)
                    case .ready(let address):
                        step("On a computer or phone on the same Wi-Fi, open", address)
                        step("Then enter this code", transfer.code)
                        Note("Keep this screen open while files are being sent. Only use this on a Wi-Fi you trust.")
                    }
                    if let name = transfer.receiving {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Receiving \(name)").font(.body(15)).foregroundStyle(palette.text)
                        }
                    }
                    ForEach(Array(transfer.received.enumerated()), id: \.offset) { _, name in
                        Label(name, systemImage: "checkmark.circle.fill").font(.body(15)).foregroundStyle(palette.good)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("Wi-Fi transfer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            start()
        }
        .onDisappear {
            transfer.stop()
            UIApplication.shared.isIdleTimerDisabled = model.saved.keepAwake && player.isActive
        }
        // iOS closes the connection in the background, so begin again with a new code.
        .onChange(of: phase) { next in
            if next == .background { transfer.stop() } else if next == .active, !transfer.isRunning { start() }
        }
    }

    private func start() {
        transfer.start { [weak model] url, isVideo in await model?.receive(url, isVideo: isVideo) ?? false }
    }

    private func step(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.body(15)).foregroundStyle(palette.secondary)
            Text(value).font(.dial(24)).foregroundStyle(palette.text).textSelection(.enabled)
                .lineLimit(1).minimumScaleFactor(0.5)
        }
    }
}
