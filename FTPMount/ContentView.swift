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
                            Button("Cancel") { mounts.cancelMount(connection) }
                        } else {
                            Button("Connect") { Task { await mounts.mount(connection) } }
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
            .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: 320)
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
            } else if store.connections.isEmpty {
                ContentUnavailableView {
                    Label("No Servers Yet", systemImage: "externaldrive.badge.plus")
                } description: {
                    Text("Add a server to browse its files in Finder.")
                } actions: {
                    Button("Add Server") { showingNewConnection = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Select a Server", systemImage: "externaldrive.connected.to.line.below")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 640, minHeight: 460)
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
            await mounts.restore(store.connections)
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
            do {
                try await mounts.remove(connection)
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
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.title3)
                .foregroundStyle(state.isMounted ? .green : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name).fontWeight(.medium).lineLimit(1)
                Text(connection.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Circle().fill(statusColor).frame(width: 7, height: 7)
                .accessibilityLabel(state.label)
        }
        .padding(.vertical, 4)
        .help("\(connection.name)\n\(connection.host)\n\(state.label)")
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
    @State private var showTransferActivity = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 12) {
                connectionHeading
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        connectionStatus.fixedSize()
                        connectionActions
                    }
                    VStack(spacing: 8) {
                        connectionStatus
                        connectionActions
                    }
                }
                Picker("Section", selection: $selectedSection) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)
            }
            .padding(16)
            .frame(maxWidth: .infinity)
            Divider()
            if selectedSection == .log {
                logs
            } else if selectedSection == .transfers && completedTransfers.isEmpty {
                ContentUnavailableView("No Completed Transfers", systemImage: "arrow.up.arrow.down",
                                       description: Text("Uploads, downloads, moves, and deletions appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if selectedSection == .overview {
                            overview
                        } else {
                            transferList
                        }
                    }
                    .frame(maxWidth: selectedSection == .overview ? 540 : 900, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(20)
                }
            }
        }
        .navigationTitle("FTP Mount")
    }

    private var connectionHeading: some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.fill.badge.icloud")
                .font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name).font(.title2.bold()).lineLimit(1).help(connection.name)
                Text("\(connection.protocolTitle) · \(connection.host):\(connection.port)")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help("\(connection.host):\(connection.port)")
            }
        }
    }

    private var connectionStatus: some View {
        HStack(spacing: 6) {
            StatusIndicator(state: state).accessibilityHidden(true)
            Text(state.label).fontWeight(.medium).lineLimit(2).help(state.label)
        }
        .font(.callout)
        .help(state.secondaryDetail(activity: activity) ?? state.label)
    }

    private var connectionActions: some View {
        HStack(spacing: 6) {
            if state.isMounted {
                Button("Show in Finder", action: onReveal)
                Button("Disconnect", action: onUnmount).buttonStyle(.borderedProminent)
            } else if canCancelMount {
                Button("Cancel", action: onCancelMount)
                    .keyboardShortcut(.cancelAction)
            } else {
                Button("Test", action: onTest).disabled(isBusy)
                Button("Connect", action: onMount).buttonStyle(.borderedProminent).disabled(isBusy)
            }
            Menu {
                Button("Edit Server", systemImage: "pencil", action: onEdit)
                Button("Delete Server", systemImage: "trash", role: .destructive, action: onDelete)
            } label: {
                Label("Server Actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(isBusy)
            .help("Server actions")
        }
        .fixedSize()
    }

    @ViewBuilder private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let detail = state.secondaryDetail(activity: activity) {
                Text(detail).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                detailRow("Remote folder", connection.normalizedRemotePath)
                detailRow("Username", connection.username)
                detailRow("Finder location", connection.safeVolumeName)
                detailRow("Protocol", connection.protocolTitle)
                detailRow("Mode", connection.readOnly ? "Read only" : "Read and write")
                detailRow("Refresh", "Every \(connection.refreshInterval) seconds")
                detailRow("Timeouts", "Connect \(connection.effectiveConnectionTimeout)s · Transfer \(connection.effectiveTransferTimeout)s")
                detailRow("At login", connection.mountAtLogin ? "Connect automatically" : "Manual")
            }
            .font(.callout)
            if case .failed(let message) = state {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private var completedTransfers: [TransferRecord] {
        transfers.filter { $0.status == .successful || $0.status == .failed || $0.status == .cancelled }
    }

    private var transferList: some View {
        let completed = completedTransfers
        return LazyVStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label("\(completed.filter { $0.status == .successful }.count) successful", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Label("\(completed.filter { $0.status == .failed }.count) failed", systemImage: "xmark.circle.fill")
                    .foregroundStyle(.red)
                Spacer()
                Button("Clear", action: onClearHistory).disabled(transfers.isEmpty)
            }
            ForEach(completed) { TransferRow(record: $0, showMessages: false) }
        }
    }

    private var logs: some View {
        VStack(alignment: .leading, spacing: 10) {
            if connection.remoteProtocol == .ftp {
                Picker("Log type", selection: $showTransferActivity) {
                    Text("FTP Commands").tag(false)
                    Text("Transfer Activity").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(maxWidth: .infinity)
            }
            if connection.remoteProtocol == .ftp && !showTransferActivity {
                FTPCommandLogView(connectionID: connection.id)
                    .id(connection.id)
            } else if transfers.isEmpty {
                ContentUnavailableView("No Activity Yet", systemImage: "list.bullet.rectangle",
                                       description: Text("Transfer attempts and retry details appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    activityLog
                        .frame(maxWidth: 900, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var activityLog: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Transfer activity").font(.headline)
                Text("Latest first").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear Activity", action: onClearHistory).disabled(transfers.isEmpty)
            }
            ForEach(transfers) { TransferRow(record: $0, showMessages: true) }
        }
    }

    private var isBusy: Bool {
        if case .syncing = state { return true }
        return false
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).fixedSize(horizontal: true, vertical: false)
            Text(value).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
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
            Image(systemName: icon).foregroundStyle(color).font(.system(size: 11, weight: .semibold))
        }
        .frame(width: 22, height: 22)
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

#Preview {
    ContentView().environmentObject(ConnectionStore()).environmentObject(MountController())
}
