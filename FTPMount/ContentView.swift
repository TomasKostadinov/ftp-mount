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
                        let state = mounts.state(for: connection)
                        if state.isMounted || state == .disconnectedLocation {
                            Button("Eject from Finder", systemImage: "eject") { eject(connection) }
                        }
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
                                 onUnmount: { eject(connection) },
                                 onReveal: { mounts.reveal(connection) },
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

    private func eject(_ connection: FTPConnection) {
        Task {
            do {
                if let preserved = try await mounts.unmount(connection) {
                    alertMessage = "Ejected from Finder. Unsynced files were recovered at \(preserved.path)"
                }
            } catch {
                alertMessage = "Could not eject \(connection.name). \(error.localizedDescription)"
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
        case .unmounted, .disconnectedLocation: .gray.opacity(0.5)
        }
    }
}

private struct ConnectionDetail: View {
    private enum Section: String, CaseIterable {
        case overview = "Overview"
        case transfers = "Transfers"
        case log = "Logs"

        var symbol: String {
            switch self {
            case .overview: "info.circle"
            case .transfers: "arrow.up.arrow.down"
            case .log: "list.bullet"
            }
        }
    }

    let connection: FTPConnection
    let state: MountState
    let activity: String?
    let transfers: [TransferRecord]
    let canCancelMount: Bool
    let onCancelMount: () -> Void
    let onMount: () -> Void
    let onUnmount: () -> Void
    let onReveal: () -> Void
    let onEdit: () -> Void
    let onClearHistory: () -> Void
    let onDelete: () -> Void
    @State private var selectedSection: Section = .overview
    @State private var usesSectionMenu = false

    private var toolbarControls: MountState.ToolbarControls {
        state.toolbarControls(canCancelMount: canCancelMount)
    }

    var body: some View {
        Group {
            switch selectedSection {
            case .log:
                FTPCommandLogView(connectionID: connection.id, remoteProtocol: connection.remoteProtocol)
                    .id(connection.id)
                    .padding(16)
                    .frame(maxHeight: .infinity, alignment: .top)
            case .transfers:
                transferHistory
                    .id(connection.id)
            case .overview:
                ScrollView {
                    overview
                        .frame(maxWidth: 540, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .padding(20)
                }
            }
        }
        .onGeometryChange(for: Bool.self) { geometry in
            ServerToolbarLayout.usesSectionMenu(in: geometry.size.width)
        } action: { usesSectionMenu = $0 }
        .navigationTitle(connection.name)
        .navigationSubtitle(state.label)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if usesSectionMenu {
                    Menu {
                        ForEach(Section.allCases, id: \.self) { section in
                            Button {
                                selectedSection = section
                            } label: {
                                Label(section.rawValue, systemImage: section == selectedSection ? "checkmark" : section.symbol)
                            }
                        }
                    } label: {
                        Label(selectedSection.rawValue, systemImage: selectedSection.symbol)
                            .labelStyle(.iconOnly)
                    }
                    .help("Switch Section")
                } else {
                    sectionPicker
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                }
            }
            ToolbarItemGroup(placement: .automatic) {
                connectionActions
                Menu {
                    Button("Edit Server", systemImage: "pencil", action: onEdit)
                    Button("Delete Server", systemImage: "trash", role: .destructive, action: onDelete)
                } label: {
                    Label("Server Actions", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
                .menuIndicator(.hidden)
                .disabled(toolbarControls == .busy || toolbarControls == .cancellable)
                .help("Server Actions")
            }
        }
    }

    private var sectionPicker: some View {
        Picker("Section", selection: $selectedSection) {
            ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }

    @ViewBuilder private var connectionActions: some View {
        switch toolbarControls {
        case .connected:
            action("Eject from Finder", icon: "eject", perform: onUnmount)
            action("Show in Finder", icon: "folder", perform: onReveal)
        case .disconnectedLocation:
            action("Eject from Finder", icon: "eject", perform: onUnmount)
            action("Connect", icon: "power", perform: onMount)
        case .cancellable:
            action("Cancel Connection", icon: "xmark", perform: onCancelMount)
                .keyboardShortcut(.cancelAction)
        case .disconnected, .busy:
            action("Connect", icon: "power", perform: onMount)
                .disabled(toolbarControls == .busy)
        }
    }

    private func action(_ title: String, icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon).labelStyle(.iconOnly)
        }
        .help(title)
    }

    @ViewBuilder private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let detail = state.secondaryDetail(activity: activity) {
                Text(detail).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                detailRow("Server", "\(connection.host):\(connection.port)")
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

    @ViewBuilder private var transferHistory: some View {
        if transfers.isEmpty {
            ContentUnavailableView("No Transfers Yet", systemImage: "arrow.up.arrow.down",
                                   description: Text("File operations and retry details appear here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let summary = TransferHistorySummary(transfers)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) { transferCounts(summary) }
                            VStack(alignment: .leading, spacing: 4) { transferCounts(summary) }
                        }
                        Spacer()
                        Button("Clear History", action: onClearHistory)
                            .fixedSize()
                    }
                    ForEach(transfers) { TransferRow(record: $0) }
                }
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(20)
            }
        }
    }

    @ViewBuilder private func transferCounts(_ summary: TransferHistorySummary) -> some View {
        if summary.active > 0 {
            Label("\(summary.active) active", systemImage: "arrow.up.arrow.down").foregroundStyle(.secondary)
        }
        Label("\(summary.successful) successful", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        Label("\(summary.failed) failed", systemImage: "xmark.circle.fill").foregroundStyle(.red)
        if summary.cancelled > 0 {
            Label("\(summary.cancelled) cancelled", systemImage: "minus.circle").foregroundStyle(.secondary)
        }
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
            if !record.messages.isEmpty {
                DisclosureGroup("Attempt details") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(record.messages.enumerated()), id: \.offset) { _, message in
                            Text(message).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 26)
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

#Preview {
    ContentView().environmentObject(ConnectionStore()).environmentObject(MountController())
}
