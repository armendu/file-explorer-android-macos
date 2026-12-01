import AppKit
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
                WelcomeScreen(unshared: model.unshared)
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
            case .held(let device, let holder):
                HeldScreen(device: device, holder: holder)
            case .ejected(let name):
                StatusScreen(symbol: "eject", title: "\(name) was ejected",
                             message: "You can unplug it now, or use it with another app.") {
                    Button("Connect Again") { model.connectAgain() }
                        .prominentButtonStyle()
                        .controlSize(.large)
                        .padding(.top, 6)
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
                .symbolEffect(.pulse, isActive: showsSpinner)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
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

/// The README's "Connecting a phone" as numbered steps; change both together.
private struct WelcomeScreen: View {
    let unshared: UnsharedAndroid?

    private static let steps: [(symbol: String, text: LocalizedStringKey)] = [
        ("cable.connector", "Connect it with a USB cable and unlock it."),
        ("hand.tap", "In the USB notification, choose **File transfer**."),
        ("xmark.app", "Quit Android File Transfer, OpenMTP or Image Capture if they’re open: only one app can talk to the phone at a time."),
    ]

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            if let unshared {
                // Plugged in but in another USB mode: say which, and the one thing to change.
                Text("\(unshared.productName) isn’t sharing its files")
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("\(Text(Self.describe(unshared.mode))) To browse its files, unlock it, tap the USB notification and choose **File transfer**.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 420)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Connect an Android device")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                steps
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(unshared == nil ? "Looking for devices…" : "Waiting for File transfer…").foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.top, 10)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.default, value: unshared)
    }

    private static func describe(_ mode: UnsharedAndroid.Mode) -> LocalizedStringKey {
        switch mode {
        case .webcam: "It’s connected as a webcam."
        case .tethering: "It’s connected for USB tethering."
        case .midi: "It’s connected as a MIDI device."
        case .noDataTransfer: "It’s connected for charging only."
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(Self.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .frame(width: 20, height: 20)
                        .background(.quaternary, in: Circle())
                        .accessibilityHidden(true)
                    Image(systemName: step.symbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    Text(step.text).fixedSize(horizontal: false, vertical: true)
                }
                // The number is drawn in a circle, so VoiceOver would otherwise skip it.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Step \(index + 1): ") + Text(step.text))
            }
        }
        .frame(maxWidth: 420, alignment: .leading)
        .padding(.top, 6)
    }
}

/// Another process has the phone open. macOS's photo import service is the usual one, and it
/// isn't an app people can quit, so it gets the command that stops it.
private struct HeldScreen: View {
    let device: String
    let holder: String

    static let photoImportService = "ptpcamerad"
    static let stopCommand = "killall -9 ptpcamerad"

    var body: some View {
        if holder == Self.photoImportService {
            StatusScreen(
                symbol: "photo.on.rectangle.angled",
                title: "macOS’s photo import service is using \(device)",
                message: "It starts when Photos or Image Capture looks for cameras, and keeps the phone until it’s stopped. Quit Photos and Image Capture, then run this in Terminal. Android Explorer connects as soon as the phone is free.",
                showsSpinner: true) {
                HStack(spacing: 8) {
                    Text(Self.stopCommand)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.stopCommand, forType: .string)
                    }
                    .help("Copy the command to paste into Terminal")
                }
                .padding(.top, 4)
            }
        } else {
            StatusScreen(
                symbol: "lock.rectangle.stack",
                title: "“\(holder)” is using \(device)",
                message: "Only one app can use the phone at a time. Quit “\(holder)” and Android Explorer connects on its own.",
                showsSpinner: true)
        }
    }
}

extension StatusScreen where Actions == EmptyView {
    init(symbol: String, title: String, message: String?, showsSpinner: Bool = false) {
        self.init(symbol: symbol, title: title, message: message, showsSpinner: showsSpinner) {}
    }
}
