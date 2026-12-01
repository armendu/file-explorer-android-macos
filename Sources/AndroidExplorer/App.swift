import AppKit
import SwiftUI

@main
struct AndroidExplorerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        @Bindable var model = appDelegate.model
        Window("Android Explorer", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 720, minHeight: 420)
        }
        .defaultSize(width: 980, height: 620)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Folder") { model.beginNewFolder() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!model.canModify)
                Button("Rename…") { model.beginRename() }
                    .disabled(!model.canModify || model.selectedRows.count != 1)
                Button("Quick Look") { model.togglePreview() }
                    .keyboardShortcut("y", modifiers: .command)
                    .disabled(!model.canPreview && model.previewURL == nil)
                Divider()
                Button("Copy Files to Device…") { model.chooseFilesToUpload() }
                    .keyboardShortcut("u", modifiers: .command)
                    .disabled(!model.canModify)
                Button("Copy to Mac…") { model.copySelectionToMac() }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                    .disabled(!model.canCopy)
                Divider()
                Button("Delete…") { model.requestDeletion() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!model.canDelete)
                Divider()
                Button("Eject \(model.deviceName)") { model.eject() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(model.device == nil || model.transfer != nil)
            }
            CommandMenu("Go") {
                Button("Back") { model.goBack() }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(!model.canGoBack)
                Button("Forward") { model.goForward() }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(!model.canGoForward)
                Button("Enclosing Folder") { model.goUp() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(!model.canGoUp)
                Button("Open") { model.selectedRows.first.map(model.open) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                    .disabled(model.selectedRows.count != 1)
            }
            CommandGroup(after: .toolbar) {
                Button("Reload") { model.reload() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.location == nil)
                Toggle("Show Hidden Files", isOn: $model.showHiddenFiles)
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Divider()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = BrowserModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Asks before abandoning a transfer, then lets it clean up its partial file and closes the session.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let transfer = model.transfer {
            let alert = NSAlert()
            alert.messageText = "Quit while a transfer is in progress?"
            alert.informativeText = "\(transfer.title) will stop, and anything only partly copied is removed."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        Task {
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
