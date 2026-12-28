import SwiftUI

struct ConnectionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var connection: FTPConnection
    @State private var password: String
    @State private var validationMessage: String?
    @State private var isSaving = false
    private let title: String
    let onSave: (FTPConnection, String) async throws -> Void

    init(connection: FTPConnection, onSave: @escaping (FTPConnection, String) async throws -> Void) {
        _connection = State(initialValue: connection)
        _password = State(initialValue: KeychainStore.password(for: connection.id))
        title = connection.host.isEmpty ? "Add Server" : "Edit Server"
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.title2.bold())
                .frame(maxWidth: .infinity)
                .padding(16)
                .accessibilityAddTraits(.isHeader)

            Form {
                Section("Server") {
                    TextField("Display name", text: $connection.name)
                    Picker("Protocol", selection: protocolBinding) {
                        ForEach(RemoteProtocol.allCases) { Text($0.title).tag($0) }
                    }
                    TextField("Hostname", text: $connection.host).textContentType(.URL)
                    TextField("Port", value: $connection.port, format: .number)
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

                Section("Finder") {
                    Toggle("Read only", isOn: $connection.readOnly)
                    Toggle("Connect when FTP Mount opens", isOn: $connection.mountAtLogin)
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

            }
            .formStyle(.grouped)
            .disabled(isSaving)

            Divider()
            VStack(alignment: .trailing, spacing: 10) {
                if let validationMessage {
                    if isSaving {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(validationMessage).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ScrollView {
                            Label(validationMessage, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 76)
                        .defaultScrollAnchor(.top)
                    }
                }
                HStack {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
                    Button("Test & Save", action: save)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(isSaving)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 420, idealWidth: 530, maxWidth: 600, minHeight: 330, idealHeight: 540)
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
