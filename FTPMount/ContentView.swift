import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var store: ConnectionStore
    @EnvironmentObject private var mounts: MountController
    @State private var selectedID: UUID?
    @State private var editingConnection: FTPConnection?
    @State private var showingNewConnection = false
    @State private var showingFileZillaImporter = false
    @State private var alertMessage: String?

    private var selectedConnection: FTPConnection? { store.connection(id: selectedID) }

    var body: some View {
        NavigationSplitView {
            List(store.connections, selection: $selectedID) { connection in
                ConnectionRow(connection: connection, state: mounts.state(for: connection))
                    .tag(connection.id)
                    .contextMenu {
                        Button("Mount") { Task { await mounts.mount(connection) } }
                            .disabled(mounts.state(for: connection).isMounted)
                        Button("Show in Finder") { mounts.reveal(connection) }
                            .disabled(!mounts.state(for: connection).isMounted)
                    }
            }
            .navigationTitle("FTP Mount")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showingNewConnection = true } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showingFileZillaImporter = true } label: {
                        Label("Import FileZilla XML", systemImage: "square.and.arrow.down")
                    }
                }
            }
            .overlay {
                if store.connections.isEmpty {
                    ContentUnavailableView {
                        Label("No FTP Servers", systemImage: "externaldrive.badge.plus")
                    } description: {
                        Text("Add a server to mount it as a disk in Finder.")
                    } actions: {
                        Button("Add Server") { showingNewConnection = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            if let connection = selectedConnection {
                ConnectionDetail(connection: connection,
                                 state: mounts.state(for: connection),
                                 activity: mounts.recentActivity[connection.id],
                                 transfers: mounts.transfers(for: connection),
                                 onMount: { Task { await mounts.mount(connection) } },
                                 onUnmount: { Task { await mounts.unmount(connection) } },
                                 onReveal: { mounts.reveal(connection) },
                                 onTest: { Task { await mounts.test(connection) } },
                                 onEdit: { editingConnection = connection },
                                 onClearHistory: { mounts.clearTransferHistory(for: connection) },
                                 onDelete: { delete(connection) })
            } else {
                ContentUnavailableView("Select a Server", systemImage: "externaldrive.connected.to.line.below")
            }
        }
        .frame(minWidth: 820, minHeight: 540)
        .sheet(isPresented: $showingNewConnection) {
            ConnectionEditor(connection: FTPConnection()) { connection, password in
                try await save(connection, password: password)
                selectedID = connection.id
            }
        }
        .sheet(item: $editingConnection) { connection in
            ConnectionEditor(connection: connection) { updated, password in
                try await save(updated, password: password)
            }
        }
        .fileImporter(isPresented: $showingFileZillaImporter, allowedContentTypes: [.xml]) { result in
            importFileZilla(result)
        }
        .alert("FTP Mount", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("OK", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
        .task {
            if selectedID == nil { selectedID = store.connections.first?.id }
            for connection in store.connections where connection.mountAtLogin {
                await mounts.mount(connection)
            }
        }
    }

    private func save(_ connection: FTPConnection, password: String) async throws {
        try await mounts.validate(connection, password: password)
        try store.save(connection, password: password)
    }

    private func importFileZilla(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let imported = try FileZillaImporter.parse(data: Data(contentsOf: url))
            for item in imported.servers {
                try store.save(item.connection, password: item.password)
            }
            selectedID = imported.servers.first?.connection.id
            var message = "Imported \(imported.servers.count) server\(imported.servers.count == 1 ? "" : "s")."
            if !imported.warnings.isEmpty { message += "\n\n" + imported.warnings.joined(separator: "\n") }
            alertMessage = message
        } catch { alertMessage = error.localizedDescription }
    }

    private func delete(_ connection: FTPConnection) {
        Task {
            if mounts.state(for: connection).isMounted { await mounts.unmount(connection) }
            do {
                try store.delete(connection)
                if selectedID == connection.id { selectedID = store.connections.first?.id }
            } catch { alertMessage = error.localizedDescription }
        }
    }
}

private struct ConnectionRow: View {
    let connection: FTPConnection
    let state: MountState

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.title3)
                .foregroundStyle(state.isMounted ? .green : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name).fontWeight(.medium)
                Text(connection.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Circle().fill(statusColor).frame(width: 8, height: 8).help(state.label)
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch state {
        case .mounted: .green
        case .syncing: .orange
        case .failed: .red
        case .unmounted: .gray.opacity(0.5)
        }
    }
}

private struct ConnectionDetail: View {
    private enum Section: String, CaseIterable { case overview = "Overview", transfers = "Transfers", log = "Log" }

    let connection: FTPConnection
    let state: MountState
    let activity: String?
    let transfers: [TransferRecord]
    let onMount: () -> Void
    let onUnmount: () -> Void
    let onReveal: () -> Void
    let onTest: () -> Void
    let onEdit: () -> Void
    let onClearHistory: () -> Void
    let onDelete: () -> Void
    @State private var selectedSection: Section = .overview

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 16) {
                    Image(systemName: "externaldrive.fill.badge.icloud")
                        .font(.system(size: 42)).foregroundStyle(.tint)
                        .frame(width: 64, height: 64)
                        .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(connection.name).font(.largeTitle.bold())
                        Text("\(connection.protocolTitle) · \(connection.host):\(connection.port)")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Edit", action: onEdit)
                }

                Picker("Section", selection: $selectedSection) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                switch selectedSection {
                case .overview:
                    overview
                case .transfers:
                    transferList
                case .log:
                    activityLog
                }
            }
            .padding(32)
        }
        .navigationTitle(connection.name)
    }

    @ViewBuilder private var overview: some View {
        VStack(alignment: .leading, spacing: 24) {
                GroupBox {
                    HStack(spacing: 14) {
                        StatusIndicator(state: state)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(state.label).font(.headline)
                            Text(statusDetail).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if state.isMounted {
                            Button("Show in Finder", action: onReveal)
                            Button("Unmount", action: onUnmount).buttonStyle(.borderedProminent)
                        } else {
                            Button("Test", action: onTest)
                            Button("Mount", action: onMount).buttonStyle(.borderedProminent).disabled(isBusy)
                        }
                    }
                    .padding(8)
                }

                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 14) {
                    detailRow("Remote folder", connection.normalizedRemotePath)
                    detailRow("Username", connection.username)
                    detailRow("Finder drive", connection.safeVolumeName)
                    detailRow("Protocol", connection.protocolTitle)
                    detailRow("Mode", connection.readOnly ? "Read only" : "Read and write")
                    detailRow("Refresh", "Every \(connection.refreshInterval) seconds")
                    detailRow("Timeouts", "Connect \(connection.effectiveConnectionTimeout)s · Transfer \(connection.effectiveTransferTimeout)s")
                    detailRow("At login", connection.mountAtLogin ? "Mount automatically" : "Manual")
                }

                if case .failed(let message) = state {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).textSelection(.enabled)
                }

                Divider()
                HStack {
                    Spacer()
                    Button("Delete Server", role: .destructive, action: onDelete)
                }
        }
    }

    @ViewBuilder private var transferList: some View {
        let completed = transfers.filter { $0.status == .successful || $0.status == .failed }
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 18) {
                Label("\(completed.filter { $0.status == .successful }.count) successful", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Label("\(completed.filter { $0.status == .failed }.count) failed", systemImage: "xmark.circle.fill")
                    .foregroundStyle(.red)
                Spacer()
                Button("Clear", action: onClearHistory).disabled(transfers.isEmpty)
            }
            if completed.isEmpty {
                ContentUnavailableView("No Completed Transfers", systemImage: "arrow.up.arrow.down",
                                       description: Text("Uploads, downloads, moves, and deletions appear here."))
            } else {
                ForEach(completed) { TransferRow(record: $0, showMessages: false) }
            }
        }
    }

    @ViewBuilder private var activityLog: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Latest first").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear Log", action: onClearHistory).disabled(transfers.isEmpty)
            }
            if transfers.isEmpty {
                ContentUnavailableView("No Activity Yet", systemImage: "list.bullet.rectangle",
                                       description: Text("Transfer attempts and retry details appear here."))
            } else {
                ForEach(transfers) { TransferRow(record: $0, showMessages: true) }
            }
        }
    }

    private var isBusy: Bool {
        if case .syncing = state { return true }
        return false
    }

    private var statusDetail: String {
        switch state {
        case .mounted(let url): activity ?? url.path
        case .syncing(let detail): detail
        case .failed: "The last operation did not complete."
        case .unmounted: "Ready to mount as a Finder disk."
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled)
        }
    }
}

private struct TransferRow: View {
    let record: TransferRecord
    let showMessages: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: record.operation.symbol)
                    .foregroundStyle(statusColor).font(.title3).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(record.operation.title).fontWeight(.semibold)
                        Text(record.path).lineLimit(1).truncationMode(.middle)
                        if let destination = record.destination {
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(destination).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    HStack(spacing: 8) {
                        Text(statusText).foregroundStyle(statusColor)
                        Text(record.startedAt, style: .time).foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    if let error = record.errorMessage, record.status == .failed {
                        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                Spacer()
            }
            if showMessages {
                ForEach(Array(record.messages.enumerated()), id: \.offset) { _, message in
                    Text(message).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .padding(.leading, 36).textSelection(.enabled)
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }

    private var statusColor: Color {
        switch record.status {
        case .successful: .green
        case .failed: .red
        case .retrying: .orange
        case .running: .blue
        }
    }

    private var statusText: String {
        switch record.status {
        case .successful: "Successful"
        case .failed: retryCount == 0 ? "Failed (not retryable)" : "Failed after \(retryCount) retr\(retryCount == 1 ? "y" : "ies")"
        case .retrying: "Retry \(max(1, retryCount))/\(max(1, record.maximumAttempts - 1))"
        case .running: "In progress"
        }
    }

    private var retryCount: Int { max(0, record.attempt - 1) }
}

private struct StatusIndicator: View {
    let state: MountState

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.15))
            Image(systemName: icon).foregroundStyle(color).font(.title2)
        }
        .frame(width: 48, height: 48)
    }

    private var color: Color {
        switch state {
        case .mounted: .green
        case .syncing: .orange
        case .failed: .red
        case .unmounted: .secondary
        }
    }

    private var icon: String {
        switch state {
        case .mounted: "checkmark"
        case .syncing: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark"
        case .unmounted: "power"
        }
    }
}

private struct ConnectionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var connection: FTPConnection
    @State private var password: String
    @State private var validationMessage: String?
    @State private var isSaving = false
    let onSave: (FTPConnection, String) async throws -> Void

    init(connection: FTPConnection, onSave: @escaping (FTPConnection, String) async throws -> Void) {
        _connection = State(initialValue: connection)
        _password = State(initialValue: KeychainStore.password(for: connection.id))
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(connection.host.isEmpty ? "Add Server" : "Edit Server").font(.title2.bold())
                Spacer()
            }
            .padding(24)

            Form {
                Section("Server") {
                    TextField("Display name", text: $connection.name)
                    Picker("Protocol", selection: protocolBinding) {
                        ForEach(RemoteProtocol.allCases) { Text($0.title).tag($0) }
                    }
                    HStack {
                        TextField("Hostname", text: $connection.host).textContentType(.URL)
                        TextField("Port", value: $connection.port, format: .number).frame(width: 80)
                    }
                    TextField("Remote folder", text: $connection.remotePath, prompt: Text("/"))
                    if connection.remoteProtocol == .ftp {
                        Picker("Security", selection: $connection.security) {
                            ForEach(FTPSecurity.allCases) { Text($0.title).tag($0) }
                        }
                        Toggle("Verify TLS certificate", isOn: $connection.verifyTLS)
                            .disabled(connection.security == .none)
                    } else {
                        Toggle("Verify SSH host key", isOn: optionalBoolBinding(\FTPConnection.verifyHostKey, default: true))
                        TextField("Private key file (optional)", text: optionalStringBinding(\FTPConnection.privateKeyPath))
                    }
                }

                Section("Credentials") {
                    TextField("Username", text: $connection.username).textContentType(.username)
                    SecureField("Password", text: $password).textContentType(.password)
                }

                Section("Mount") {
                    Toggle("Read only", isOn: $connection.readOnly)
                    Toggle("Mount when FTP Mount opens", isOn: $connection.mountAtLogin)
                    Stepper("Check remote changes every \(connection.refreshInterval) seconds",
                            value: $connection.refreshInterval, in: 5...3600, step: 5)
                }

                Section("Timeouts") {
                    Stepper("Connection timeout: \(connection.effectiveConnectionTimeout) seconds",
                            value: optionalIntBinding(\FTPConnection.connectionTimeout, default: 15), in: 3...120)
                    Stepper("Transfer timeout: \(connection.effectiveTransferTimeout) seconds",
                            value: optionalIntBinding(\FTPConnection.transferTimeout, default: 600),
                            in: 30...86400, step: 30)
                }

                if let validationMessage {
                    Label(validationMessage, systemImage: isSaving ? "network" : "exclamationmark.triangle.fill")
                        .foregroundStyle(isSaving ? Color.secondary : Color.red)
                        .textSelection(.enabled)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
                Button { save() } label: {
                    if isSaving { ProgressView().controlSize(.small) } else { Text("Test & Save") }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(isSaving)
            }
            .padding(20)
        }
        .frame(width: 590, height: 720)
    }

    private func save() {
        connection.host = connection.host.trimmingCharacters(in: .whitespacesAndNewlines)
        connection.name = connection.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !connection.host.isEmpty else { validationMessage = "Hostname is required."; return }
        guard !connection.host.contains(where: { $0.isWhitespace || "/?#@".contains($0) }) else {
            validationMessage = "Enter a hostname without a scheme, path, or spaces."
            return
        }
        guard !connection.name.isEmpty else { validationMessage = "Display name is required."; return }
        guard (1...65535).contains(connection.port) else { validationMessage = "Port must be between 1 and 65535."; return }
        isSaving = true
        validationMessage = "Testing \(connection.protocolTitle) connection…"
        Task {
            do {
                try await onSave(connection, password)
                dismiss()
            } catch {
                validationMessage = error.localizedDescription
                isSaving = false
            }
        }
    }

    private var protocolBinding: Binding<RemoteProtocol> {
        Binding(get: { connection.remoteProtocol }, set: { newValue in
            let oldValue = connection.remoteProtocol
            if connection.port == oldValue.defaultPort { connection.port = newValue.defaultPort }
            if newValue == .sftp && connection.username == "anonymous" { connection.username = "" }
            connection.protocolKind = newValue
        })
    }

    private func optionalStringBinding(_ keyPath: WritableKeyPath<FTPConnection, String?>) -> Binding<String> {
        Binding(get: { connection[keyPath: keyPath] ?? "" }, set: { connection[keyPath: keyPath] = $0 })
    }

    private func optionalBoolBinding(_ keyPath: WritableKeyPath<FTPConnection, Bool?>, default defaultValue: Bool) -> Binding<Bool> {
        Binding(get: { connection[keyPath: keyPath] ?? defaultValue }, set: { connection[keyPath: keyPath] = $0 })
    }

    private func optionalIntBinding(_ keyPath: WritableKeyPath<FTPConnection, Int?>, default defaultValue: Int) -> Binding<Int> {
        Binding(get: { connection[keyPath: keyPath] ?? defaultValue }, set: { connection[keyPath: keyPath] = $0 })
    }
}

#Preview {
    ContentView().environmentObject(ConnectionStore()).environmentObject(MountController())
}
