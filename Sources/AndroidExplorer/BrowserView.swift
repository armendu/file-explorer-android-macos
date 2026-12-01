import AppKit
import Combine
import MTPKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct BrowserView: View {
    @Environment(BrowserModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } detail: {
            FileTable()
                .bottomBar { PathBar() }
                .overlay(alignment: .bottom) {
                    if let transfer = model.transfer {
                        TransferPanel(transfer: transfer)
                            .padding(.bottom, 44)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.snappy, value: model.transfer != nil)
        }
        .navigationTitle(model.location?.path.last?.name ?? model.deviceName)
        .navigationSubtitle(model.deviceName)
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search this folder")
        .toolbar { BrowserToolbar() }
        .sheet(isPresented: Binding(isPresent: $model.namePrompt)) { NameSheet() }
        .confirmationDialog(deletionTitle, isPresented: Binding(isPresent: $model.pendingDeletion),
                            presenting: model.pendingDeletion) { pending in
            Button("Delete", role: .destructive) { model.confirmDeletion(pending) }
        } message: { pending in
            Text("This permanently removes \(pending.rows.count == 1 ? "it" : "them") from \(model.deviceName). It can’t be undone.")
        }
    }

    private var deletionTitle: String {
        let targets = model.pendingDeletion?.rows ?? []
        return targets.count == 1 ? "Delete “\(targets[0].name)”?" : "Delete \(targets.count) items?"
    }
}

private struct BrowserToolbar: ToolbarContent {
    @Environment(BrowserModel.self) private var model

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            ControlGroup {
                Button { model.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                    .help("Go back")
                    .disabled(!model.canGoBack)
                Button { model.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                    .help("Go forward")
                    .disabled(!model.canGoForward)
            }
            .controlGroupStyle(.navigation)
        }
        // Glass groups, Finder-style: what adds to the device, what copies off it, then Delete apart.
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.beginNewFolder() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .help("Create a folder on the device")
                .disabled(!model.canModify)
            Button { model.chooseFilesToUpload() } label: { Label("Copy to Device", systemImage: "square.and.arrow.up") }
                .help("Copy files from your Mac into this folder")
                .disabled(!model.canModify)
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.copySelectionToMac() } label: { Label("Copy to Mac", systemImage: "square.and.arrow.down") }
                .help("Copy the selected items to your Mac")
                .disabled(!model.canCopy)
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.requestDeletion() } label: { Label("Delete", systemImage: "trash") }
                .help("Delete the selected items from the device")
                .disabled(!model.canDelete)
        }
    }
}

/// New Folder and Rename; the sheet stays open until the name is valid, so nothing typed is lost.
private struct NameSheet: View {
    @Environment(BrowserModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let isRenaming = model.namePrompt?.row != nil
        let problem = model.nameProblem
        VStack(alignment: .leading, spacing: 10) {
            Text(isRenaming ? "Rename" : "New Folder").font(.headline)
            TextField("Name", text: $model.nameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.commitName() }
            Text(problem ?? " ")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
                .accessibilityHidden(problem == nil)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.namePrompt = nil }
                    .keyboardShortcut(.cancelAction)
                Button(isRenaming ? "Rename" : "Create") { model.commitName() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || !model.canModify)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    @Environment(BrowserModel.self) private var model

    var body: some View {
        List(selection: Binding(
            get: { model.location?.storageID },
            set: { id in
                if let storage = model.storages.first(where: { $0.id == id }), id != model.location?.storageID {
                    model.open(storage: storage)
                }
            })) {
            Section {
                ForEach(model.storages) { StorageRow(storage: $0).tag($0.id) }
            } header: {
                DeviceHeader()
            }
        }
        .listStyle(.sidebar)
    }
}

/// The phone itself, above its storages: a name you can read at a glance rather than a faint
/// section label, and Eject beside it as in Finder.
private struct DeviceHeader: View {
    @Environment(BrowserModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "smartphone")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.deviceName)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.deviceName)
                Text("Connected over USB")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button { model.eject() } label: { Image(systemName: "eject") }
                .buttonStyle(.borderless)
                .help("Eject \(model.deviceName) so another app can use it")
                .accessibilityLabel("Eject \(model.deviceName)")
                .disabled(model.transfer != nil)
        }
        .textCase(nil)
        .padding(.top, 2)
        .padding(.bottom, 6)
        .accessibilityElement(children: .contain)
    }
}

private struct StorageRow: View {
    let storage: MTPStorage
    /// Increased on the selected row, where an accent bar would vanish into the accent highlight.
    @Environment(\.backgroundProminence) private var prominence

    private var used: Double {
        storage.capacity == 0 ? 0 : Double(storage.capacity - storage.freeSpace) / Double(storage.capacity)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: storage.symbolName)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(storage.displayName + (storage.isReadOnly ? " (read-only)" : "")).lineLimit(1)
                if storage.capacity > 0 {
                    usageBar
                    Text("\(byteCount(storage.freeSpace)) free of \(byteCount(storage.capacity))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    /// Drawn rather than a ProgressView: on a selected row macOS paints the native bar in the
    /// highlight's own blue, so the fill disappeared.
    private var usageBar: some View {
        let selected = prominence == .increased
        // Nearly full is a warning, not an error; the words below say the same.
        let fill: Color = used > 0.9 ? .orange : selected ? .white : .accentColor
        return Capsule()
            .fill(selected ? AnyShapeStyle(.white.opacity(0.3)) : AnyShapeStyle(.quaternary))
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(fill)
                        .frame(width: max(proxy.size.height, proxy.size.width * min(max(used, 0), 1)))
                }
            }
            .frame(height: 4)
            .accessibilityElement()
            .accessibilityLabel("Space used")
            .accessibilityValue(Text(used, format: .percent.precision(.fractionLength(0))))
    }
}

// MARK: - File table

private struct FileTable: View {
    @Environment(BrowserModel.self) private var model
    @State private var isDropTarget = false
    @State private var dateFormatter = Self.makeDateFormatter()

    var body: some View {
        @Bindable var model = model
        Table(of: FileRow.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { row in
                HStack(spacing: 6) {
                    FileIcon(type: row.type).frame(width: 16, height: 16).accessibilityHidden(true)
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                }
            }
            .width(min: 180, ideal: 360)
            TableColumn("Date Modified", value: \.modified) { row in
                Text(row.object.modified.map(dateFormatter.string(from:)) ?? "--")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 120, ideal: 170)
            TableColumn("Size", value: \.size) { row in
                Text(row.isFolder ? "--" : byteCount(row.size))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Kind", value: \.kind) { row in
                Text(row.kind).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 140)
        } rows: {
            ForEach(model.visibleRows) { row in
                if !row.isFolder {
                    TableRow(row).draggable(DeviceFileDrag(object: row.object, model: model))
                } else {
                    TableRow(row)
                }
            }
        }
        // Space previews, as in Finder; while the preview is open it follows the selection.
        .onKeyPress(.space) {
            guard model.isPreviewing || model.canPreview else { return .ignored }
            model.togglePreview()
            return .handled
        }
        .onChange(of: model.selection) {
            // Also while the first copy is still on its way, so the panel opens on what's selected.
            if model.isPreviewing { model.previewSelection() }
        }
        .quickLookPreview(Binding(get: { model.previewURL }, set: { if $0 == nil { model.closePreview() } }))
        .contextMenu(forSelectionType: UInt32.self) { ids in
            let targets = model.rows(for: ids)
            if targets.isEmpty {
                Button("New Folder") { model.beginNewFolder() }.disabled(!model.canModify)
                Button("Copy Files to Device…") { model.chooseFilesToUpload() }.disabled(!model.canModify)
                Divider()
                Button("Reload") { model.reload() }
            }
            if targets.count == 1, let row = targets.first {
                Button(row.isFolder ? "Open" : "Open with Default App") { model.open(row) }
                if !row.isFolder {
                    Button("Quick Look “\(row.name)”") {
                        model.selection = ids
                        model.previewSelection()
                    }
                    .disabled(model.transfer != nil)
                }
                Button("Rename…") {
                    model.selection = ids
                    model.beginRename()
                }
                .disabled(!model.canModify)
                Divider()
            }
            if !targets.isEmpty {
                Button("Copy \(targets.count == 1 ? "" : "\(targets.count) Items ")to Mac…") {
                    model.selection = ids
                    model.copySelectionToMac()
                }
                .disabled(model.transfer != nil)
                Button(targets.count == 1 ? "Copy Name" : "Copy Names") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(targets.map(\.name).joined(separator: "\n"), forType: .string)
                }
                Divider()
                Button("Delete…", role: .destructive) {
                    model.selection = ids
                    model.requestDeletion()
                }
                .disabled(!model.canModify)
            }
        } primaryAction: { ids in
            if let row = model.rows(for: ids).first, ids.count == 1 { model.open(row) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.canModify else { return false }
            model.upload(urls)
            return true
        } isTargeted: { isDropTarget = $0 && model.canModify }
        .overlay {
            if isDropTarget {
                // Names the folder the files will land in, so the target isn't a guess.
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.06))
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 3)
                    // A material capsule reads with every accent colour; white on yellow doesn't.
                    Text("Copy to “\(model.location?.path.last?.name ?? model.deviceName)”")
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .glassCapsule()
                        .padding(.horizontal, 24)
                        .padding(.bottom, 14)
                }
                .padding(2)
                .allowsHitTesting(false)
            }
        }
        .overlay { emptyState }
        // A formatter keeps the pattern it was made with, so a new 12/24-hour or region setting,
        // or midnight turning "Today" into "Yesterday", needs a new one.
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: .NSCalendarDayChanged))
            .receive(on: RunLoop.main)) { _ in dateFormatter = Self.makeDateFormatter() }
    }

    /// Finder's dates: "Today at 14:03", then the date.
    private static func makeDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }

    @ViewBuilder private var emptyState: some View {
        if model.isLoading && model.rows.isEmpty {
            ProgressView("Loading…").controlSize(.small)
        } else if let error = model.listError {
            ContentUnavailableView {
                Label("Couldn’t open this folder", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { model.reload() }
            }
        } else if !model.isLoading && model.visibleRows.isEmpty {
            if !model.searchText.isEmpty {
                ContentUnavailableView.search(text: model.searchText)
            } else if model.rows.isEmpty {
                ContentUnavailableView("Empty folder", systemImage: "folder",
                                       description: model.canModify
                                           ? Text("Drop files here, or choose File › Copy Files to Device… (⌘U).") : nil)
            } else {
                ContentUnavailableView("Only hidden files", systemImage: "eye.slash",
                                       description: Text("Choose View › Show Hidden Files (⇧⌘.) to see them."))
            }
        }
    }
}

/// Dragging a device file to Finder copies it from the device on drop.
private struct DeviceFileDrag: Transferable {
    let object: MTPObject
    let model: BrowserModel

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { drag in
            SentTransferredFile(try await drag.model.exportForDrag(drag.object))
        }
        .suggestedFileName { $0.object.name }
    }
}

private struct FileIcon: View {
    let type: UTType
    @MainActor private static var cache: [UTType: NSImage] = [:]

    var body: some View {
        Image(nsImage: Self.icon(for: type)).resizable().interpolation(.high)
    }

    @MainActor private static func icon(for type: UTType) -> NSImage {
        if let cached = cache[type] { return cached }
        let image = NSWorkspace.shared.icon(for: type)
        cache[type] = image
        return image
    }
}

// MARK: - Path bar & transfer panel

private struct PathBar: View {
    @Environment(BrowserModel.self) private var model

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: model.currentStorage?.symbolName ?? "internaldrive")
                .foregroundStyle(.secondary)
                .imageScale(.small)
            if let path = model.location?.path {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(path.enumerated()), id: \.offset) { index, crumb in
                            if index > 0 {
                                Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).accessibilityHidden(true)
                            }
                            Button(crumb.name) { model.go(toCrumbAt: index) }
                                .buttonStyle(.plain)
                                .foregroundStyle(index == path.count - 1 ? .primary : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            Spacer(minLength: 12)
            if model.isLoading && !model.rows.isEmpty {
                ProgressView().controlSize(.mini)
            }
            Text(model.statusText).foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 30)
    }
}

private struct TransferPanel: View {
    @Environment(BrowserModel.self) private var model
    let transfer: Transfer

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(transfer.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Cancel") { model.cancelTransfer() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(transfer.cancelRequested)
            }
            Group {
                if let fraction = transfer.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .accessibilityLabel(transfer.title)
            HStack {
                Text(transfer.cancelRequested ? "Cancelling…" : transfer.detail)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if transfer.totalBytes > 0 {
                    Text(amounts).monospacedDigit().lineLimit(1).layoutPriority(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 420)
        .glassPanel(cornerRadius: 22)
    }

    /// "1.2 GB of 3.4 GB · 28 MB/s · About 1 min left" once there's a speed to go on.
    private var amounts: String {
        var parts = ["\(byteCount(transfer.completedBytes)) of \(byteCount(transfer.totalBytes))"]
        if !transfer.cancelRequested, let rate = transfer.rate(), rate > 0 {
            parts.append("\(byteCount(UInt64(rate)))/s")
            if let left = transfer.remaining() {
                parts.append("About \(left.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))) left")
            }
        }
        return parts.joined(separator: " · ")
    }
}
