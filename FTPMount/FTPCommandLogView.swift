import SwiftUI

struct FTPCommandLogView: View {
    let connectionID: UUID
    @State private var records: [FTPCommandRecord] = []
    @State private var filter = ""
    @State private var verb: String?
    @State private var selection: UUID?

    var body: some View {
        let visible = records.filter { $0.matches(filter, verb: verb) }
        let verbs = Set(records.map(\.verb)).sorted()
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    commandControls(verbs)
                    searchField.frame(minWidth: 175)
                    clearCommandsButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    searchField
                    HStack {
                        commandControls(verbs)
                        Spacer()
                        clearCommandsButton
                    }
                }
            }
            Text("\(visible.count) of \(records.count) commands · Newest first")
                .font(.caption)
                .foregroundStyle(.secondary)

            if visible.isEmpty {
                Group {
                    if records.isEmpty {
                        ContentUnavailableView("No FTP Commands Yet", systemImage: "terminal",
                                               description: Text("Commands appear when this server is tested or used in Finder."))
                    } else {
                        ContentUnavailableView("No Matching Commands", systemImage: "line.3.horizontal.decrease")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geometry in
                    let record = visible.first { $0.id == selection }
                    if CommandLogLayout.showsSideBySide(in: geometry.size.width) {
                        HSplitView {
                            commandList(visible).frame(minWidth: 190, idealWidth: 270)
                            replyPane(record).frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else {
                        VSplitView {
                            commandList(visible).frame(minHeight: 64, idealHeight: geometry.size.height * 0.45)
                            replyPane(record).frame(maxWidth: .infinity, minHeight: 68, maxHeight: .infinity)
                        }
                    }
                }
            }
        }
        .task(id: connectionID) {
            while !Task.isCancelled {
                let id = connectionID
                let latest = await Task.detached { FTPCommandLogStore.shared.records(for: id) }.value
                guard !Task.isCancelled else { break }
                if latest != records {
                    records = latest
                    if let verb, !records.contains(where: { $0.verb == verb }) { self.verb = nil }
                }
                do { try await Task.sleep(for: .milliseconds(500)) }
                catch { break }
            }
        }
    }

    private func commandControls(_ verbs: [String]) -> some View {
        Picker("Command", selection: $verb) {
            Text("All Commands").tag(nil as String?)
            ForEach(verbs, id: \.self) { Text($0).tag(Optional($0)) }
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel("Command type")
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Filter commands or replies", text: $filter)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Filter commands or replies")
            if !filter.isEmpty {
                Button("Clear Filter", systemImage: "xmark.circle.fill") { filter = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
    }

    private var clearCommandsButton: some View {
        Button("Clear Commands", role: .destructive) {
            FTPCommandLogStore.shared.clear(connectionID: connectionID)
            records = []
            selection = nil
            verb = nil
        }
        .fixedSize()
        .disabled(records.isEmpty)
    }

    private func commandList(_ visible: [FTPCommandRecord]) -> some View {
        List(visible, selection: $selection) { record in
            HStack(spacing: 8) {
                Text(record.command).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let code = record.replyCode {
                    Text(code).foregroundStyle(.secondary)
                }
            }
            .font(.system(.callout, design: .monospaced))
            .help(record.command)
            .tag(record.id)
        }
        .listStyle(.plain)
        .accessibilityLabel("FTP commands")
    }

    @ViewBuilder private func replyPane(_ record: FTPCommandRecord?) -> some View {
        if let record {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(record.timestamp.formatted(date: .abbreviated, time: .standard))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(record.command)
                        .font(.system(.body, design: .monospaced).bold())
                    Text("Server Reply").font(.headline)
                    Text(record.response.isEmpty ? "No server reply recorded." : record.response)
                        .font(.system(.body, design: .monospaced))
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .id(record.id)
        } else {
            Text("Select a command to read its reply.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(12)
        }
    }
}
