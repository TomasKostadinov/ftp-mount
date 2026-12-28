import SwiftUI

struct FTPCommandLogView: View {
    let connectionID: UUID
    let remoteProtocol: RemoteProtocol
    @State private var records: [FTPCommandRecord] = []
    @State private var filter = ""
    @State private var verb: String?
    @State private var outcome: FTPCommandRecord.Outcome?
    @State private var selection: UUID?

    var body: some View {
        let visible = records.filter { $0.matches(filter, verb: verb, outcome: outcome) }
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
                        ContentUnavailableView("No Commands Yet", systemImage: "terminal",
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
                            commandList(visible).frame(minWidth: 230, idealWidth: 320)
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
        .onChange(of: visible.map(\.id), initial: true) { _, ids in
            if selection.map(ids.contains) != true { selection = ids.first }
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
        HStack(spacing: 8) {
            Picker("Command type", selection: $verb) {
                Text("All Commands").tag(nil as String?)
                ForEach(verbs, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Picker("Result", selection: $outcome) {
                Text("All Results").tag(nil as FTPCommandRecord.Outcome?)
                ForEach(FTPCommandRecord.Outcome.allCases, id: \.self) { result in
                    Text(result.rawValue).tag(Optional(result))
                }
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Filter commands and output", text: $filter)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Filter commands and output")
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
            outcome = nil
        }
        .fixedSize()
        .disabled(records.isEmpty)
    }

    private func commandList(_ visible: [FTPCommandRecord]) -> some View {
        List(visible, selection: $selection) { record in
            VStack(alignment: .leading, spacing: 3) {
                Text(record.command).font(.system(.callout, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    resultLabel(record)
                    Spacer(minLength: 4)
                    Text(record.timestamp, style: .time)
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            .help(record.command)
            .accessibilityElement(children: .combine)
            .tag(record.id)
        }
        .listStyle(.plain)
        .accessibilityLabel("Command history")
    }

    @ViewBuilder private func replyPane(_ record: FTPCommandRecord?) -> some View {
        if let record {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        resultLabel(record)
                        Spacer()
                        Text(record.timestamp.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    inspectorSection("Sent", text: record.command)
                    Divider()
                    inspectorSection(remoteProtocol == .sftp ? "Received Output" : "Server Reply",
                                     text: record.response.trimmingCharacters(in: .newlines))
                    if let data = record.receivedData {
                        Divider()
                        inspectorSection("Directory Listing", text: data)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .id(record.id)
        } else {
            Text("Select a command to inspect it.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(12)
        }
    }

    private func inspectorSection(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            if text.isEmpty {
                Text("No output.").foregroundStyle(.secondary)
            } else {
                Text(text).font(.system(.callout, design: .monospaced))
            }
        }
    }

    private func resultLabel(_ record: FTPCommandRecord) -> some View {
        let text = [record.replyCode, record.outcome.rawValue].compactMap { $0 }.joined(separator: " · ")
        return Text(text).foregroundStyle(record.outcome == .failed ? Color.red : Color.secondary)
    }
}
