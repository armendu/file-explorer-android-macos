import MTPKit
import SwiftUI

struct ContentView: View {
    @Environment(BrowserModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
            switch model.state {
            case .connected:
                BrowserView()
            case .waiting:
                StatusScreen(
                    symbol: "cable.connector",
                    title: "Connect an Android device",
                    message: "Plug in your phone or tablet with a USB cable, unlock it, then tap the “Charging this device via USB” notification and choose File transfer.")
            case .connecting(let name):
                StatusScreen(symbol: "cable.connector", title: "Connecting to \(name)…", message: nil, showsSpinner: true)
            case .locked:
                StatusScreen(
                    symbol: "lock.iphone",
                    title: "Unlock \(model.deviceName)",
                    message: "The device is connected but isn’t sharing its files. Unlock it and make sure File transfer is selected in the USB notification.",
                    showsSpinner: true)
            case .failed(let message):
                StatusScreen(symbol: "exclamationmark.triangle", title: "Can’t access the device",
                             message: message + "\nRetrying automatically…", showsSpinner: true)
            case .ejected(let name):
                StatusScreen(symbol: "eject", title: "\(name) was ejected",
                             message: "You can unplug it now, or use it with another app.") {
                    Button("Connect Again") { model.connectAgain() }
                }
            }
        }
        .alert(model.alert?.title ?? "", isPresented: Binding(isPresent: $model.alert)) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.alert?.message ?? "")
        }
    }
}

extension Binding where Value == Bool {
    /// True while `optional` holds a value; setting false clears it.
    init<Wrapped: Sendable>(isPresent optional: Binding<Wrapped?>) {
        self.init(get: { optional.wrappedValue != nil }, set: { if !$0 { optional.wrappedValue = nil } })
    }
}

struct StatusScreen<Actions: View>: View {
    let symbol: String
    let title: String
    let message: String?
    var showsSpinner = false
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            Text(title).font(.title2.weight(.semibold))
            if let message {
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 420)
            }
            if showsSpinner { ProgressView().controlSize(.small).padding(.top, 4) }
            actions
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension StatusScreen where Actions == EmptyView {
    init(symbol: String, title: String, message: String?, showsSpinner: Bool = false) {
        self.init(symbol: symbol, title: title, message: message, showsSpinner: showsSpinner) {}
    }
}
