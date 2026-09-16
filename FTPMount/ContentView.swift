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
                        if mounts.canCancelMount(connection) {
                            Button("Cancel Mount") { mounts.cancelMount(connection) }
                        } else {
                            Button("Mount") { Task { await mounts.mount(connection) } }
                                .disabled(mounts.state(for: connection).isMounted || {
                                    if case .syncing = mounts.state(for: connection) { return true }
                                    return false
                                }())
                        }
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
                                 canCancelMount: mounts.canCancelMount(connection),
                                 onCancelMount: { mounts.cancelMount(connection) },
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
    private enum Section: String, CaseIterable { case overview = "Overview", transfers = "Transfers", log = "Logs" }

    let connection: FTPConnection
    let state: MountState
    let activity: String?
    let transfers: [TransferRecord]
    let canCancelMount: Bool
    let onCancelMount: () -> Void
    let onMount: () -> Void
    let onUnmount: () -> Void
    let onReveal: () -> Void
    let onTest: () -> Void
    let onEdit: () -> Void
    let onClearHistory: () -> Void
    let onDelete: () -> Void
    @State private var selectedSection: Section = .overview

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        connectionHeading
                        Spacer(minLength: 12)
                        connectionActions
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        connectionHeading
                        connectionActions
                    }
                }
                HStack(spacing: 6) {
                    StatusIndicator(state: state)
                    Text(state.label).fontWeight(.medium)
                    Text("·").foregroundStyle(.tertiary)
                    Text(statusDetail).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(statusDetail)
                }
                .font(.caption)
                Picker("Section", selection: $selectedSection) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedSection {
                    case .overview:
                        overview
                    case .transfers:
                        transferList
                    case .log:
                        activityLog
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .navigationTitle(connection.name)
    }

    private var connectionHeading: some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.fill.badge.icloud")
                .font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name).font(.title3.bold()).lineLimit(1)
                Text("\(connection.protocolTitle) · \(connection.host):\(connection.port)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var connectionActions: some View {
        HStack(spacing: 6) {
            if state.isMounted {
                Button("Show in Finder", action: onReveal)
                Button("Unmount", action: onUnmount).buttonStyle(.borderedProminent)
            } else if canCancelMount {
                Button("Cancel Mount", action: onCancelMount)
                    .keyboardShortcut(.cancelAction)
            } else {
                Button("Test", action: onTest).disabled(isBusy)
                Button("Mount", action: onMount).buttonStyle(.borderedProminent).disabled(isBusy)
            }
            Divider().frame(height: 16)
            Button("Edit", action: onEdit).disabled(isBusy)
            Menu {
                Button("Delete Server", role: .destructive, action: onDelete).disabled(isBusy)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More server actions")
            .accessibilityLabel("More server actions")
        }
        .controlSize(.small)
        .fixedSize()
    }

    @ViewBuilder private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                detailRow("Remote folder", connection.normalizedRemotePath)
                detailRow("Username", connection.username)
                detailRow("Finder drive", connection.safeVolumeName)
                detailRow("Protocol", connection.protocolTitle)
                detailRow("Mode", connection.readOnly ? "Read only" : "Read and write")
                detailRow("Refresh", "Every \(connection.refreshInterval) seconds")
                detailRow("Timeouts", "Connect \(connection.effectiveConnectionTimeout)s · Transfer \(connection.effectiveTransferTimeout)s")
                detailRow("At login", connection.mountAtLogin ? "Mount automatically" : "Manual")
            }
            .font(.callout)
            if case .failed(let message) = state {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var transferList: some View {
        let completed = transfers.filter { $0.status == .successful || $0.status == .failed || $0.status == .cancelled }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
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
            FTPCommandLogView(connectionID: connection.id)
                .id(connection.id)
            Divider()
            HStack {
                Text("Transfer activity").font(.headline)
                Text("Latest first").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear Activity", action: onClearHistory).disabled(transfers.isEmpty)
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
        case .unmounted: activity ?? "Ready to mount as a Finder disk."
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: record.operation.symbol)
                    .foregroundStyle(statusColor).font(.body).frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(record.operation.title).fontWeight(.semibold)
                        Text(record.path).lineLimit(1).truncationMode(.middle)
                        if let destination = record.destination {
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(destination).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    HStack(spacing: 4) {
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
                        .padding(.leading, 26).textSelection(.enabled)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
    }

    private var statusColor: Color {
        switch record.status {
        case .successful: .green
        case .failed: .red
        case .retrying: .orange
        case .running: .blue
        case .cancelled: .secondary
        }
    }

    private var statusText: String {
        switch record.status {
        case .successful: "Successful"
        case .failed: retryCount == 0 ? "Failed (not retryable)" : "Failed after \(retryCount) retr\(retryCount == 1 ? "y" : "ies")"
        case .retrying: "Retry \(max(1, retryCount))/\(max(1, record.maximumAttempts - 1))"
        case .running: "In progress"
        case .cancelled: "Cancelled"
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


private struct FTPCommandLogView: View {
    let connectionID: UUID
    @State private var records: [FTPCommandRecord] = []
    @State private var filter = ""
    @State private var selection: UUID?

    private var filteredRecords: [FTPCommandRecord] {
        records.filter { $0.matches(filter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("FTP commands").font(.headline)
                TextField("Filter commands or responses", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Filter commands or responses")
                Button("Clear Commands") {
                    FTPCommandLogStore.shared.clear(connectionID: connectionID)
                    records = []
                    selection = nil
                }
                .disabled(records.isEmpty)
            }
            .controlSize(.small)
            Text("\(filteredRecords.count) of \(records.count) commands · This session · Latest first")
                .font(.caption).foregroundStyle(.secondary)
            if records.isEmpty {
                ContentUnavailableView("No FTP Commands Yet", systemImage: "terminal",
                                       description: Text("FTP and FTPS commands appear here as they run."))
            } else {
                HSplitView {
                    List(selection: $selection) {
                        ForEach(filteredRecords) { record in
                            HStack(spacing: 8) {
                                Text(record.timestamp, style: .time)
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(record.command).font(.system(.callout, design: .monospaced))
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            .help(record.command)
                            .listRowInsets(EdgeInsets(top: 3, leading: 6, bottom: 3, trailing: 6))
                            .tag(record.id)
                        }
                    }
                    .listStyle(.plain)
                    .environment(\.defaultMinListRowHeight, 24)
                    .overlay {
                        if filteredRecords.isEmpty { Text("No matching commands").foregroundStyle(.secondary) }
                    }
                    .frame(minWidth: 180)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if let record = filteredRecords.first(where: { $0.id == selection }) {
                                Text(record.command).font(.system(.body, design: .monospaced).bold())
                                Text("Server response").font(.headline)
                                Text(record.response.isEmpty ? "No response received yet." : record.response)
                                    .font(.system(.body, design: .monospaced))
                            } else {
                                Text("Select a command to view its response.").foregroundStyle(.secondary)
                            }
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                    }
                    .frame(minWidth: 220)
                }
                .frame(height: 320)
            }
        }
        .task(id: connectionID) {
            while !Task.isCancelled {
                records = FTPCommandLogStore.shared.records(for: connectionID)
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { break }
            }
        }
    }
}
