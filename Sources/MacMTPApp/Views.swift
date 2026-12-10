import AppKit
import ServiceManagement
import SwiftUI

import MTPKit
import SupportKit
import TransferKit

// This file avoids SwiftUI's own property wrappers on purpose: with the Command Line Tools
// (no full Xcode), SwiftUI's macro plugin isn't shipped, so @State and friends can't expand.
// All state therefore lives in AppModel, which uses @Observable — that macro's plugin ships —
// and every binding here is built by hand with Binding(get:set:).

@main
struct MacMTPMain: App {
    let model = AppModel()

    var body: some Scene {
        WindowGroup {
            AppWindow(model: model)
                .frame(minWidth: 780, minHeight: 560)
                .onAppear { model.start() }
        }
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView(model: model)
        }
    }
}

// MARK: - Window

struct AppWindow: View {
    var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            StatusBar(model: model)
            Divider()
            if !model.diagnosis.issues.isEmpty {
                IssueList(issues: model.diagnosis.issues)
                Divider()
            }
            if let error = model.listingError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                Divider()
            }
            Browser(model: model)
                .overlay(dropHighlight)
                .dropDestination(for: URL.self) { urls, _ in
                    Task { await model.upload(urls) }
                    return !urls.isEmpty
                } isTargeted: { targeted in
                    model.dropTargeted = targeted && model.session != nil
                }
        }
        .safeAreaInset(edge: .bottom) { TransferPanel(model: model) }
        .sheet(item: Binding(
            get: { model.importPlan },
            set: { if $0 == nil { model.cancelImport() } }
        )) { _ in ImportSheet(model: model) }
        .sheet(isPresented: Binding(
            get: { model.showingDiagnostics },
            set: { model.showingDiagnostics = $0 }
        )) { DiagnosticsSheet(model: model) }
    }

    @ViewBuilder private var dropHighlight: some View {
        if model.dropTargeted {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor, lineWidth: 3)
                .padding(4)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Status bar

struct StatusBar: View {
    var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(model.diagnosis.isReady ? Color.green : (model.link.device != nil ? Color.orange : Color.gray))
                .frame(width: 9, height: 9)
            Text(model.diagnosis.headline)
                .lineLimit(1)
                .truncationMode(.tail)
            if model.isListing {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button {
                Task { await model.scanForNewPhotos() }
            } label: {
                Label("Import New Photos", systemImage: "photo.on.rectangle.angled")
            }
            .disabled(!model.diagnosis.isReady || model.isScanningForNewPhotos)
            .help("Copies the phone's photos and videos that haven't been brought over before.")

            Button {
                model.showingDiagnostics = true
            } label: {
                Image(systemName: "stethoscope")
            }
            .help("Export a diagnostics report.")

            Button {
                Task { await model.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(!model.diagnosis.isReady)
            .help("Read the folder again.")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Issues

struct IssueList: View {
    let issues: [ConnectionIssue]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(issues) { issue in
                IssueCard(issue: issue)
                if issue.id != issues.last?.id { Divider().padding(.leading, 12) }
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
    }
}

struct IssueCard: View {
    let issue: ConnectionIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(issue.title, systemImage: icon)
                .font(.headline)
            Text(issue.explanation)
                .foregroundStyle(.secondary)
            ForEach(Array(issue.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                    Text(step)
                }
            }
            if let address = issue.settingsAddress {
                Button("Open System Settings") {
                    NSWorkspace.shared.open(address)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var icon: String {
        switch issue {
        case .noPhoneFound: return "iphone.slash"
        case .fileTransferOff: return "bolt"
        case .heldByAnotherApp: return "person.badge.key"
        case .phoneNotResponding: return "questionmark.diamond"
        case .phoneIsFull: return "externaldrive.badge.exclamationmark"
        case .phoneSharesNoStorage: return "lock.iphone"
        case .folderKeptByAndroid: return "folder.badge.questionmark"
        case .finderVolumeNotEnabled: return "menubar.dock.rectangle"
        }
    }
}

// MARK: - Browser

struct Browser: View {
    var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    Task { await model.goUp() }
                } label: {
                    Image(systemName: "chevron.up")
                }
                .disabled(model.path.isEmpty || !model.diagnosis.isReady)
                .help("Up one folder.")

                breadcrumb

                Spacer()

                if model.storages.count > 1 {
                    Picker("Storage", selection: Binding(
                        get: { model.selectedStorage ?? model.storages.first?.id },
                        set: { if let id = $0 { Task { await model.selectStorage(id) } } }
                    )) {
                        ForEach(model.storages) { storage in
                            Text(storage.description).tag(storage.id)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                Menu {
                    Button("Download…") { Task { await model.downloadViaPanel() } }
                    Button("Upload Files…") { Task { await model.uploadViaPanel() } }
                } label: {
                    Label("Transfer", systemImage: "arrow.up.arrow.down")
                }
                .disabled(!model.diagnosis.isReady)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if model.entries.isEmpty && !model.isListing && model.listingError == nil {
                ContentUnavailableView(
                    "Nothing here",
                    systemImage: "folder",
                    description: Text(model.diagnosis.isReady ? "This folder is empty." : "Connect a phone to see its files.")
                )
            } else {
                fileList
            }
        }
    }

    private var breadcrumb: some View {
        HStack(spacing: 2) {
            ForEach(Array(model.breadcrumb.enumerated()), id: \.offset) { index, name in
                if index > 0 {
                    Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                }
                Button(name.truncated(to: 24)) {
                    Task { await model.popTo(index) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(index == model.breadcrumb.count - 1 ? Color.primary : Color.secondary)
                .disabled(index > model.path.count || !model.diagnosis.isReady)
            }
        }
    }

    private var fileList: some View {
        List(selection: Binding(
            get: { model.selection },
            set: { model.selection = $0 }
        )) {
            ForEach(model.entries) { entry in
                EntryRow(entry: entry)
                    .tag(entry.handle)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        Task { await model.open(entry) }
                    }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: UInt32.self) { _ in
            Button("Download…") { Task { await model.downloadViaPanel() } }
            Divider()
            Button("Refresh") { Task { await model.refresh() } }
        } primaryAction: { handles in
            if let handle = handles.first, let entry = model.entries.first(where: { $0.handle == handle }) {
                Task { await model.open(entry) }
            }
        }
    }
}

private extension String {
    func truncated(to length: Int) -> String {
        count <= length ? self : prefix(length - 1) + "…"
    }
}

struct EntryRow: View {
    let entry: PhoneObject

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(entry.isDirectory ? Color.accentColor : Color.secondary)
                .frame(width: 18)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if entry.isDirectory {
                Text("folder").foregroundStyle(.tertiary)
            } else {
                Text(entry.isSizeKnown ? ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file) : "—")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 70, alignment: .trailing)
                Text(entry.modified.map { Self.dateFormatter.string(from: $0) } ?? "")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 110)
            }
        }
        .padding(.vertical, 1)
    }

    private var icon: String {
        if entry.isDirectory { return "folder.fill" }
        switch entry.kind {
        case .image: return "photo"
        case .video: return "video.fill"
        case .audio: return "music.note"
        default: return "doc"
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()
}

// MARK: - Transfer panel

struct TransferPanel: View {
    var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if !model.queueItems.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    Text("Transfers").font(.headline)
                    Text("\(model.queueItems.count)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Pause") { model.pauseAll() }
                    Button("Resume") { model.resumeAll() }
                    Button("Clear Finished") { model.clearFinished() }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
                List(model.queueItems) { entry in
                    TransferRow(entry: entry, model: model)
                }
                .listStyle(.inset)
                .frame(height: min(CGFloat(model.queueItems.count) * 34 + 16, 190))
            }
        }
    }
}

struct TransferRow: View {
    let entry: QueueEntry
    var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: entry.transfer.direction == .download ? "arrow.down.circle" : "arrow.up.circle")
                .foregroundStyle(color)
            Text(entry.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            switch entry.state {
            case .running(let progress, _, _):
                ProgressView(value: progress)
                    .frame(width: 130)
                Text("\(Int(progress * 100))%").monospacedDigit().frame(width: 36, alignment: .trailing)
            case .waiting:
                stateLabel("waiting")
            case .paused(let reason):
                stateLabel(reason.message)
                Button("Cancel") { model.cancel(entry) }
            case .finished(.copied(let bytes, _)), .finished(.replaced(let bytes, _)):
                Text("\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) ✓")
                    .foregroundStyle(.secondary)
            case .finished(.skipped(let reason)):
                Text(reasonText(reason)).foregroundStyle(.secondary)
            case .finished:
                EmptyView()
            case .failed(let failure):
                Text(failure.message).foregroundStyle(.red).lineLimit(1).truncationMode(.tail)
                Button("Retry") { model.retry(entry) }
            case .cancelled:
                Text("Cancelled").foregroundStyle(.secondary)
                Button("Retry") { model.retry(entry) }
            }
            Button {
                model.remove(entry)
            } label: {
                Image(systemName: "xmark").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(entry.state.isRunning)
        }
        .padding(.vertical, 2)
    }

    private var color: Color {
        switch entry.state {
        case .failed: return .red
        case .finished: return .green
        default: return .accentColor
        }
    }

    private func stateLabel(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).lineLimit(1)
    }

    private func reasonText(_ reason: SkipReason) -> String {
        switch reason {
        case .alreadyThere, .sameFile: return "already on this Mac"
        case .alreadyOnPhone: return "already on the phone"
        }
    }
}

// MARK: - Import sheet

struct ImportSheet: View {
    var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let plan = model.importPlan {
                Label("New photos", systemImage: "photo.on.rectangle.angled")
                    .font(.headline)

                let photos = plan.candidates.filter(\.object.isImage).count
                let videos = plan.candidates.filter(\.object.isVideo).count
                if plan.candidates.isEmpty {
                    Text("Everything on the phone has been brought over already.")
                } else {
                    Text("\(photos) photo(s)\(videos > 0 ? " and \(videos) video(s)" : "") haven't been copied to this Mac before.")
                }

                HStack {
                    Text("Copy to:").foregroundStyle(.secondary)
                    Text(plan.destination?.path ?? "—")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") {
                        Task {
                            if let url = pickDirectory("Where should the new photos go?") {
                                model.setImportDestination(url)
                            }
                        }
                    }
                }

                Toggle("Add them to the Photos library", isOn: Binding(
                    get: { model.importPlan?.addToPhotos ?? false },
                    set: { model.setImportAddsToPhotos($0) }
                ))

                HStack {
                    Spacer()
                    Button("Cancel") {
                        model.cancelImport()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button("Import \(plan.candidates.count) Item(s)") {
                        Task { await model.runImport() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(plan.candidates.isEmpty || plan.destination == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

// MARK: - Diagnostics sheet

struct DiagnosticsSheet: View {
    var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Diagnostics", systemImage: "stethoscope")
                .font(.headline)
            Text("A report that describes what the Mac sees and what was said to the phone. Account names, disk names and serial numbers are removed; file names are not. Read it before sending it.")
                .foregroundStyle(.secondary)
            if let savedTo = model.diagnosticsSavedTo {
                Label("Saved to \(savedTo.path)", systemImage: "checkmark.circle")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                Spacer()
                Button("Done") {
                    model.showingDiagnostics = false
                }
                .keyboardShortcut(.defaultAction)
                Button("Save Report…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "MacMTP diagnostics.txt"
                    if panel.runModal() == .OK, let url = panel.url {
                        model.writeDiagnostics(to: url)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

// MARK: - Settings

struct SettingsView: View {
    var model: AppModel

    var body: some View {
        Form {
            Section("When a file name is already taken") {
                Picker("Downloading to this Mac:", selection: Binding(
                    get: { model.downloadsPolicy },
                    set: { model.downloadsPolicy = $0 }
                )) {
                    ForEach(CollisionPolicy.allCases, id: \.self) { policy in
                        Text(policy.description).tag(policy)
                    }
                }
                Picker("Uploading to the phone:", selection: Binding(
                    get: { model.uploadsPolicy },
                    set: { model.uploadsPolicy = $0 }
                )) {
                    ForEach(CollisionPolicy.allCases, id: \.self) { policy in
                        Text(policy.description).tag(policy)
                    }
                }
            }
            Section("Importing photos") {
                Toggle("Include videos", isOn: Binding(
                    get: { model.importVideos },
                    set: { model.importVideos = $0 }
                ))
            }
            Section("General") {
                Toggle("Open MacMTP when I log in", isOn: Binding(
                    get: { model.loginEnabled },
                    set: { model.setLoginItem($0) }
                ))
                if let error = model.loginError {
                    Text(error).foregroundStyle(.red)
                }
                LabeledContent("Version", value: AppModel.version)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 320)
    }
}

// MARK: - Shared helpers

extension CollisionPolicy {
    var description: String {
        switch self {
        case .keepBoth: return "Keep both (number the new one)"
        case .overwrite: return "Replace the one that's there"
        case .skip: return "Leave it out"
        case .skipIfSame: return "Leave it out if it's the same file"
        }
    }
}

func pickDirectory(_ message: String) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.message = message
    return panel.runModal() == .OK ? panel.url : nil
}
