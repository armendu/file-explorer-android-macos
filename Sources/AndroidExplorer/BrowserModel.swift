import AppKit
import Foundation
import MTPKit
import Observation
import UniformTypeIdentifiers

struct Crumb: Hashable {
    let handle: UInt32?
    let name: String
}

struct Location: Hashable {
    let storageID: UInt32
    let path: [Crumb]
    var folderHandle: UInt32? { path.last?.handle }
}

struct FileRow: Identifiable, Hashable, Sendable {
    let object: MTPObject
    let kind: String
    let type: UTType

    var id: UInt32 { object.id }
    var name: String { object.name }
    var isFolder: Bool { object.isFolder }
    var size: UInt64 { object.size }
    var modified: Date { object.modified ?? .distantPast }

    func matches(_ other: String) -> Bool { FileName.matchKey(name) == FileName.matchKey(other) }

    var opensDirectly: Bool {
        let safe: [UTType] = [.image, .audiovisualContent, .pdf, .plainText, .rtf, .compositeContent, .json]
        // Web archives are composite content, not HTML, yet open in Safari and run their scripts.
        let risky: [UTType] = [.script, .executable, .svg, .html, .webArchive]
        return safe.contains { type.conforms(to: $0) } && !risky.contains { type.conforms(to: $0) }
    }

    init(_ object: MTPObject) {
        self.object = object
        let ext = (object.name as NSString).pathExtension
        type = object.isFolder ? .folder : (UTType(filenameExtension: ext) ?? .data)
        kind = type.localizedDescription ?? (ext.isEmpty ? "Document" : "\(ext.uppercased()) file")
    }
}

struct Transfer {
    var title: String
    var detail = "Preparing…"
    var completedBytes: UInt64 = 0
    var totalBytes: UInt64 = 0
    var completedSteps = 0
    var totalSteps = 0
    var cancelRequested = false
    /// System uptime when the steps began, after any folder scanning, so speed isn't diluted by
    /// the scan. Uptime rather than the wall clock, which can be changed mid-copy.
    var started: TimeInterval?

    /// The longest estimate worth showing; sizes come from the device, so anything is possible.
    static let longestEstimate: TimeInterval = 100 * 3600

    /// Bytes per second so far; nil until there's enough to go on, so the first guess isn't wild.
    func rate(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard let started, completedBytes > 0 else { return nil }
        let elapsed = now - started
        return elapsed >= 2 ? Double(completedBytes) / elapsed : nil
    }

    /// Time left at the current speed: whole seconds under a minute, then whole minutes, rounded
    /// up so 3,599 s reads "1 hr" rather than "60 min". Nil when there's no estimate worth showing.
    func remaining(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Duration? {
        guard !cancelRequested, let rate = rate(at: now), rate > 0 else { return nil }
        let seconds = Double(totalBytes - min(completedBytes, totalBytes)) / rate
        guard seconds.isFinite, seconds >= 1, seconds <= Self.longestEstimate else { return nil }
        return .seconds(seconds < 60 ? seconds.rounded(.up) : (seconds / 60).rounded(.up) * 60)
    }

    /// By bytes when there are any, otherwise by steps (deletes); nil while preparing.
    var fraction: Double? {
        if totalBytes > 0 { return min(1, Double(completedBytes) / Double(totalBytes)) }
        return totalSteps > 0 ? Double(completedSteps) / Double(totalSteps) : nil
    }
}

extension UInt64 {
    /// Sizes come from the device, so adding them up mustn't be able to trap.
    func saturatingAdd(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}

struct TransferStep {
    let label: String
    let bytes: UInt64
    let action: (ProgressBox) async throws -> Void
}

struct AlertMessage {
    let title: String
    let message: String
}

enum NamePrompt {
    case newFolder
    case rename(FileRow)

    var row: FileRow? {
        if case .rename(let row) = self { row } else { nil }
    }
}

enum ConnectionState {
    case waiting
    case connecting(String)
    case locked
    case connected
    case failed(String)
    /// Another process has the phone open; `by` is its name from the registry.
    case held(device: String, by: String)
    case ejected(String)
}

@MainActor
@Observable
final class BrowserModel {
    private(set) var state: ConnectionState = .waiting
    private(set) var device: MTPDevice?
    /// An Android device plugged in without file transfer, shown while waiting.
    private(set) var unshared: UnsharedAndroid?
    private(set) var storages: [MTPStorage] = []

    private(set) var location: Location?
    private(set) var rows: [FileRow] = [] { didSet { updateVisibleRows() } }
    private(set) var visibleRows: [FileRow] = []
    private(set) var isLoading = false
    private(set) var listError: String?
    private var backStack: [Location] = []
    private var forwardStack: [Location] = []
    private var loadTask: Task<Void, Never>?

    var selection = Set<UInt32>()
    var sortOrder = [KeyPathComparator(\FileRow.name, comparator: .localizedStandard)] { didSet { updateVisibleRows() } }
    var searchText = "" { didSet { updateVisibleRows() } }
    var showHiddenFiles = false { didSet { updateVisibleRows() } }

    private(set) var transfer: Transfer?
    /// The local copy Quick Look is showing; nil closes the panel.
    private(set) var previewURL: URL?
    /// The file the preview should show next, while its copy is on its way.
    private var previewWanted: MTPObject?
    private var previewLoading: UInt32?
    private var previewLoader: Task<Void, Never>?
    /// Copies already made this session, so arrowing back to a file doesn't fetch it again.
    private var previewCopies: [String: URL] = [:]
    var alert: AlertMessage?
    var pendingDeletion: PendingDeletion?
    var namePrompt: NamePrompt?
    var nameDraft = ""

    struct PendingDeletion: Sendable {
        let device: MTPDevice
        let rows: [FileRow]
    }

    /// Where devices come from: the USB registry, or a fake in tests.
    struct DeviceSource: Sendable {
        var candidates: @Sendable () -> [MTPCandidate] = MTPDeviceFinder.candidates
        var unsharedAndroids: @Sendable () -> [UnsharedAndroid] = MTPDeviceFinder.unsharedAndroids
        var open: @Sendable (MTPCandidate, @escaping @Sendable () -> Void) throws -> MTPDevice = {
            try MTPDeviceFinder.open($0, onDisconnect: $1)
        }
    }

    let source: DeviceSource

    init(autoConnect: Bool = true, source: DeviceSource = DeviceSource()) {
        self.source = source
        guard autoConnect else { return }
        LocalFiles.clearTemporaryFiles()
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await tick()
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    // MARK: Derived state

    var deviceName: String { device?.name ?? "" }
    var currentStorage: MTPStorage? { storages.first { $0.id == location?.storageID } }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { (location?.path.count ?? 0) > 1 }
    var selectedRows: [FileRow] { rows(for: selection) }
    var canPreview: Bool { device != nil && selectedRows.contains { !$0.isFolder } }
    var canCopy: Bool { !selectedRows.isEmpty && transfer == nil }
    var canModify: Bool { location != nil && currentStorage?.isReadOnly == false && transfer == nil }
    var canDelete: Bool { canModify && !selectedRows.isEmpty }

    var statusText: String {
        let count = visibleRows.count
        let selected = selectedRows.count
        var text = selected > 0 ? "\(selected) of \(count) selected" : "\(count) item\(count == 1 ? "" : "s")"
        if let storage = currentStorage { text += ", \(byteCount(storage.freeSpace)) available" }
        return text
    }

    func rows(for ids: Set<UInt32>) -> [FileRow] { visibleRows.filter { ids.contains($0.id) } }

    private func updateVisibleRows() {
        var list = rows
        if !showHiddenFiles { list.removeAll { $0.name.hasPrefix(".") } }
        if !searchText.isEmpty { list.removeAll { !$0.name.localizedCaseInsensitiveContains(searchText) } }
        let sorted = list.sorted(using: sortOrder)
        visibleRows = sorted.filter(\.isFolder) + sorted.filter { !$0.isFolder }
    }

    // MARK: Connection

    /// One poll of the USB registry; runs every 1.5 s while the app is open.
    func tick() async {
        switch state {
        case .waiting, .failed, .held:
            let candidates = source.candidates()
            unshared = candidates.isEmpty ? source.unsharedAndroids().first : nil
            // Opening one another process holds only fails, so say who has it instead of trying.
            let free = candidates.filter { $0.holder == nil }
            if !free.isEmpty {
                await connect(free)
            } else if let held = candidates.first, let holder = held.holder {
                state = .held(device: held.productName, by: holder)
            } else {
                state = .waiting
            }
        case .ejected:
            if source.candidates().isEmpty { state = .waiting }
        case .locked:
            await refreshStorages()
        case .connected, .connecting:
            break
        }
    }

    private func connect(_ candidates: [MTPCandidate]) async {
        switch state {
        case .waiting, .held: state = .connecting(candidates[0].productName)
        default: break
        }
        var firstError: Error?
        for candidate in candidates {
            let onDisconnect: @Sendable () -> Void = { [weak self] in
                Task { @MainActor in self?.deviceWentAway() }
            }
            do {
                await attach(try await Self.open(candidate, with: source, onDisconnect: onDisconnect))
                return
            } catch {
                firstError = firstError ?? error
            }
        }
        state = .failed(firstError?.localizedDescription ?? "The device couldn’t be opened.")
    }

    /// Opening blocks on USB I/O, so it runs on a dispatch thread rather than the shared task pool.
    private nonisolated static func open(_ candidate: MTPCandidate, with source: DeviceSource,
                                         onDisconnect: @escaping @Sendable () -> Void) async throws -> MTPDevice {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try source.open(candidate, onDisconnect) })
            }
        }
    }

    func attach(_ opened: MTPDevice) async {
        device = opened
        await refreshStorages()
    }

    /// Called from the device's disconnect callback; callbacks from older devices find a live device and do nothing.
    func deviceWentAway() {
        guard device?.isDisconnected == true else { return }
        releaseDevice()
        state = .waiting
    }

    /// Ends the session so another app can use the device; reconnects once it's unplugged or on request.
    func eject() {
        guard device != nil, transfer == nil else { return }
        let name = deviceName
        releaseDevice()
        state = .ejected(name)
    }

    func connectAgain() {
        if case .ejected = state { state = .waiting }
    }

    /// Stops any transfer, waits for its cleanup, then ends the session.
    func shutdown() async {
        cancelTransfer()
        for _ in 0..<100 where transfer != nil { try? await Task.sleep(for: .milliseconds(100)) }
        await device?.close()
    }

    private func releaseDevice() {
        if let old = device { Task { await old.close() } }
        device = nil
        storages = []
        location = nil
        rows = []
        selection = []
        backStack = []
        forwardStack = []
        listError = nil
        pendingDeletion = nil
        previewURL = nil
        previewWanted = nil
        // A session's previews can be gigabytes of video; the next launch would only clear them then.
        Self.removeCopies(previewCopies.values)
        previewCopies = [:]
        namePrompt = nil
        loadTask?.cancel()
        isLoading = false
        transfer?.cancelRequested = true
    }

    func refreshStorages() async {
        guard let device else { return }
        do {
            let list = try await device.storages()
            guard self.device === device else { return }
            storages = list
            guard let first = list.first else {
                state = .locked
                return
            }
            state = .connected
            if location == nil || currentStorage == nil { open(storage: first, recordHistory: false) }
        } catch {
            guard self.device === device else { return }
            releaseDevice()
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: Navigation

    func open(storage: MTPStorage, recordHistory: Bool = true) {
        navigate(to: Location(storageID: storage.id, path: [Crumb(handle: nil, name: storage.displayName)]),
                 recordHistory: recordHistory)
    }

    func open(_ row: FileRow) {
        guard let location else { return }
        if row.isFolder {
            navigate(to: Location(storageID: location.storageID,
                                  path: location.path + [Crumb(handle: row.id, name: row.name)]))
        } else {
            openFile(row)
        }
    }

    func go(toCrumbAt index: Int) {
        guard let location, index < location.path.count - 1 else { return }
        navigate(to: Location(storageID: location.storageID, path: Array(location.path.prefix(index + 1))))
    }

    func goUp() {
        if let location, canGoUp { go(toCrumbAt: location.path.count - 2) }
    }

    func goBack() {
        guard let previous = backStack.popLast(), let location else { return }
        forwardStack.append(location)
        navigate(to: previous, recordHistory: false)
    }

    func goForward() {
        guard let next = forwardStack.popLast(), let location else { return }
        backStack.append(location)
        navigate(to: next, recordHistory: false)
    }

    func reload() {
        guard let location else { return }
        navigate(to: location, recordHistory: false)
        Task { await refreshStorages() }
    }

    private func navigate(to target: Location, recordHistory: Bool = true) {
        if recordHistory, let location, location != target {
            backStack.append(location)
            forwardStack.removeAll()
        }
        if location != target {
            selection = []
            searchText = ""
            rows = []
        }
        location = target
        load(target)
    }

    private func load(_ target: Location) {
        guard let device else { return }
        loadTask?.cancel()
        isLoading = true
        listError = nil
        loadTask = Task {
            defer { if !Task.isCancelled { isLoading = false } }
            do {
                let objects = try await device.children(storage: target.storageID, parent: target.folderHandle)
                guard !Task.isCancelled else { return }
                rows = objects.map(FileRow.init)
                selection = selection.filter { id in rows.contains { $0.id == id } }
            } catch {
                guard !Task.isCancelled, !device.isDisconnected else { return }
                rows = []
                listError = error.localizedDescription
            }
        }
    }

    // MARK: Transfers

    func cancelTransfer() { transfer?.cancelRequested = true }

    /// Documents and media open in their app; anything that could run code is only shown in Finder.
    func openFile(_ row: FileRow) {
        perform("Opening “\(row.name)”") { [self] in
            let url = try await downloadToTemporaryFile(row.object)
            if row.opensDirectly {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                alert = AlertMessage(title: "“\(row.name)” wasn’t opened",
                                     message: "Files of this kind can run code, so it’s shown in Finder instead.")
            }
        }
    }

    // MARK: Quick Look

    /// Space: preview the selected file, or close the preview.
    /// Open, or still copying the file it will open.
    var isPreviewing: Bool { previewURL != nil || previewWanted != nil }

    func togglePreview() {
        if isPreviewing { closePreview() } else { previewSelection() }
    }

    /// Each copy is alone in its own folder in the app's temporary directory.
    private static func removeCopies(_ urls: some Collection<URL>) {
        guard !urls.isEmpty else { return }
        let folders = urls.map { $0.deletingLastPathComponent() }
        Task.detached(priority: .utility) {
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
        }
    }

    func closePreview() {
        previewURL = nil
        previewWanted = nil
        if previewLoading != nil { cancelTransfer() }
    }

    /// Shows the first selected file in Quick Look, which renders it in its own sandboxed process
    /// without running it. The file is copied to the Mac first; a newer selection cancels the copy
    /// of an older one, so arrowing through a folder doesn't queue up every file.
    func previewSelection() {
        guard let object = selectedRows.first(where: { !$0.isFolder })?.object else { return }
        previewWanted = object
        if previewLoader == nil {
            previewLoader = Task { await loadPreviews() }
        } else if let loading = previewLoading, loading != object.id {
            cancelTransfer()
        }
    }

    private func loadPreviews() async {
        defer { previewLoader = nil }
        while let object = previewWanted, let device {
            let key = "\(object.id) \(object.size) \(object.modified?.timeIntervalSince1970 ?? -1)"
            if let url = previewCopies[key], FileManager.default.fileExists(atPath: url.path) {
                previewWanted = nil
                previewURL = url
                continue
            }
            previewLoading = object.id
            defer { previewLoading = nil }
            do {
                let url = try await withTransfer("Previewing “\(object.name)”") { try await downloadToTemporaryFile(object) }
                // The phone was unplugged meanwhile. Carry on rather than return: Space may already
                // have asked for a file on the device that replaced it.
                guard self.device === device else {
                    Self.removeCopies([url])
                    continue
                }
                previewCopies[key] = url
                if previewWanted?.id == object.id {
                    previewWanted = nil
                    previewURL = url
                }
            } catch MTPError.cancelled {
                // Superseded by another file, in which case the loop moves on; otherwise closed or cancelled.
                if previewWanted?.id == object.id { previewWanted = nil }
            } catch MTPError.transferInProgress {
                previewWanted = nil
                NSSound.beep()
            } catch {
                guard self.device === device else { continue }
                previewWanted = nil
                alert = AlertMessage(title: "“\(object.name)” can’t be previewed", message: error.localizedDescription)
            }
        }
    }

    /// Used by drag-out; shows progress and can be cancelled like any other transfer.
    func exportForDrag(_ object: MTPObject) async throws -> URL {
        try await withTransfer("Copying “\(object.name)”") { try await downloadToTemporaryFile(object) }
    }

    private func downloadToTemporaryFile(_ object: MTPObject) async throws -> URL {
        guard let device else { throw MTPError.disconnected }
        let folder = LocalFiles.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(object.name)
        try await runSteps([TransferStep(label: object.name, bytes: object.size) { progress in
            try await device.download(object, to: url, progress: progress.update)
        }])
        return url
    }

    func copySelectionToMac() {
        guard canCopy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Copy Here"
        panel.message = "Choose where to copy \(Self.describe(selectedRows.map(\.name)))."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        copySelection(to: folder)
    }

    func copySelection(to folder: URL) {
        let objects = selectedRows.map(\.object)
        guard let device, canCopy else { return }
        perform("Copying \(Self.describe(objects.map(\.name)))") { [self] in
            let plan = try await TransferPlanner.download(objects, into: folder) { try await self.scan($0, on: device) }
            for url in plan.folders {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                LocalFiles.markQuarantined(url)
            }
            try await runSteps(plan.files.map { item in
                TransferStep(label: item.object.name, bytes: item.object.size) { progress in
                    try await device.download(item.object, to: item.destination, progress: progress.update)
                }
            })
        }
    }

    func chooseFilesToUpload() {
        guard canModify else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Copy to Device"
        guard panel.runModal() == .OK else { return }
        upload(panel.urls)
    }

    /// Copies Mac files and folders into the current folder; taken names get " 2" etc.
    func upload(_ urls: [URL]) {
        let ownTemp = LocalFiles.temporaryDirectory.resolvingSymlinksInPath().path + "/"
        let sources = urls.filter { $0.isFileURL && !$0.resolvingSymlinksInPath().path.hasPrefix(ownTemp) }
        guard let device, let location, let storage = currentStorage, canModify, !sources.isEmpty else { return }

        perform("Copying \(Self.describe(sources.map(\.lastPathComponent))) to \(device.name)", reloadAfter: true) { [self] in
            let plan = try await Task.detached { try TransferPlanner.upload(sources) }.value
            let needed = plan.reduce(UInt64(0)) { $0.saturatingAdd($1.size) }
            let available = try await device.storages().first { $0.id == storage.id }?.freeSpace ?? 0
            guard needed <= available else { throw MTPError.notEnoughSpace(needed: needed, available: available) }

            let existing = try await device.children(storage: storage.id, parent: location.folderHandle).map(\.name)
            let names = try TransferPlanner.deviceNames(for: plan, existing: existing)

            var handles: [[String]: UInt32] = [:]
            try await runSteps(zip(plan, names).map { item, name in
                TransferStep(label: name, bytes: item.size) { progress in
                    var parent = location.folderHandle
                    if item.path.count > 1 {
                        guard let created = handles[Array(item.path.dropLast())] else {
                            throw MTPError.localFile("The folder for “\(name)” wasn’t created.")
                        }
                        parent = created
                    }
                    let created = item.isFolder
                        ? try await device.makeFolder(name, storage: storage.id, parent: parent)
                        : try await device.upload(item.source, as: name, storage: storage.id, parent: parent,
                                                  progress: progress.update)
                    handles[item.path] = created.id
                }
            })
        }
    }

    func beginNewFolder() {
        guard canModify else { return }
        nameDraft = FileName.unique("untitled folder", isFolder: true) { name in rows.contains { $0.matches(name) } }
        namePrompt = .newFolder
    }

    func beginRename() {
        guard canModify, selectedRows.count == 1, let row = selectedRows.first else { return }
        nameDraft = row.name
        namePrompt = .rename(row)
    }

    /// Why the drafted name can't be used, shown live in the name sheet.
    var nameProblem: String? {
        guard let prompt = namePrompt else { return nil }
        let name = trimmedDraft
        if name == prompt.row?.name { return nil }
        if let problem = FileName.deviceNameProblem(name) { return problem }
        guard let clash = rows.first(where: { $0.matches(name) && $0.id != prompt.row?.id }) else { return nil }
        return "An item named “\(clash.name)” already exists here."
    }

    private var trimmedDraft: String { nameDraft.trimmingCharacters(in: .whitespacesAndNewlines) }

    func commitName() {
        guard let prompt = namePrompt, nameProblem == nil, let device, let location, canModify else { return }
        namePrompt = nil
        let name = trimmedDraft
        guard let original = prompt.row else {
            perform("Creating “\(name)”", reloadAfter: true) { [self] in
                selection = [try await device.makeFolder(name, storage: location.storageID, parent: location.folderHandle).id]
            }
            return
        }
        guard name != original.name else { return }
        perform("Renaming “\(original.name)”", reloadAfter: true) { [self] in
            selection = [try await device.rename(original.object, to: name).id]
        }
    }

    func requestDeletion() {
        guard let device, canDelete else { return }
        pendingDeletion = PendingDeletion(device: device, rows: selectedRows)
    }

    func confirmDeletion(_ pending: PendingDeletion) {
        pendingDeletion = nil
        guard pending.device === device else { return }
        perform("Deleting \(Self.describe(pending.rows.map(\.name)))", reloadAfter: true) { [self] in
            try await runSteps(pending.rows.map { row in
                TransferStep(label: row.name, bytes: 0) { _ in try await pending.device.delete(row.object) }
            })
        }
    }

    private func scan(_ folder: MTPObject, on device: MTPDevice) async throws -> [MTPObject] {
        if transfer?.cancelRequested != false { throw MTPError.cancelled }
        transfer?.detail = "Scanning “\(folder.name)”…"
        return try await device.children(storage: folder.storageID, parent: folder.id)
    }

    private func withTransfer<T>(_ title: String, _ work: () async throws -> T) async throws -> T {
        guard transfer == nil else { throw MTPError.transferInProgress }
        transfer = Transfer(title: title)
        defer { transfer = nil }
        return try await work()
    }

    private func perform(_ title: String, reloadAfter: Bool = false, _ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await withTransfer(title, work)
            } catch where (error as? MTPError) != .cancelled {
                alert = AlertMessage(title: "\(title) failed", message: error.localizedDescription)
            } catch {}
            if reloadAfter { reload() }
        }
    }

    func runSteps(_ steps: [TransferStep]) async throws {
        transfer?.totalBytes = steps.reduce(UInt64(0)) { $0.saturatingAdd($1.bytes) }
        transfer?.totalSteps = steps.count
        transfer?.started = ProcessInfo.processInfo.systemUptime
        var done: UInt64 = 0
        for (index, step) in steps.enumerated() {
            if transfer?.cancelRequested != false { throw MTPError.cancelled }
            transfer?.detail = steps.count > 1 ? "\(index + 1) of \(steps.count): \(step.label)" : step.label
            let progress = ProgressBox()
            let base = done
            let watcher = Task { [weak self] in
                while !Task.isCancelled {
                    self?.transfer?.completedBytes = base.saturatingAdd(progress.bytes)
                    if self?.transfer?.cancelRequested != false { progress.cancel() }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { watcher.cancel() }
            try await step.action(progress)
            done = done.saturatingAdd(step.bytes)
            transfer?.completedBytes = done
            transfer?.completedSteps = index + 1
        }
    }

    private static func describe(_ names: [String]) -> String {
        names.count == 1 ? "“\(names[0])”" : "\(names.count) items"
    }
}

/// Progress and cancel flag shared between the USB queue and the UI.
final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedBytes: UInt64 = 0
    private var cancelled = false

    var bytes: UInt64 { lock.withLock { storedBytes } }
    func cancel() { lock.withLock { cancelled = true } }

    /// Records progress; false once cancelled.
    @Sendable func update(_ bytes: UInt64) -> Bool {
        lock.withLock {
            storedBytes = bytes
            return !cancelled
        }
    }
}
