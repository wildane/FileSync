import SwiftUI
import UIKit

// Skrin tetapan sambungan.
struct SettingsView: View {
    @ObservedObject var vm: SyncViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var password: String = ""
    @State private var showPublicKey: Bool = false
    @State private var copied: Bool = false

    var body: some View {
        NavigationStack {
            Form {
                Section("PC Connection") {
                    TextField("Host / IP", text: binding(\.host))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    TextField("SSH Port", value: binding(\.port), format: .number)
                        .keyboardType(.numberPad)

                    TextField("Username", text: binding(\.username))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("SSH Key (main method)") {
                    if vm.publicKey.isEmpty {
                        Text("No SSH key yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            showPublicKey.toggle()
                        } label: {
                            Label(showPublicKey ? "Hide public key" : "Show public key", systemImage: "key")
                        }

                        if showPublicKey {
                            Text(vm.publicKey)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                                .padding(.vertical, 4)

                            Button {
                                UIPasteboard.general.string = vm.publicKey
                                copied = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                            } label: {
                                Label(copied ? "Copied" : "Copy public key", systemImage: copied ? "checkmark" : "doc.on.doc")
                            }
                        }
                    }

                    Button {
                        vm.generateKey()
                        showPublicKey = true
                    } label: {
                        Label(vm.publicKey.isEmpty ? "Generate key" : "Generate new key", systemImage: "key.fill")
                    }
                }

                Section {
                    Toggle("Use password (optional)", isOn: binding(\.usePassword))
                    if vm.settings.usePassword {
                        SecureField("SSH password", text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Password (optional)")
                } footer: {
                    Text("Key is the main method. Password is only a fallback.")
                }

                Section("Help") {
                    Text("1. Copy the public key.\n2. On the PC, add it to ~/.ssh/authorized_keys.\n3. Make sure the PC SSH server is running.\n4. Set host, username, then load shared folders.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        vm.savePassword(password)
                        dismiss()
                    }
                }
            }
            .onAppear {
                password = vm.loadPassword()
                vm.ensureKeyExists()
            }
            .onDisappear {
                vm.savePassword(password)
            }
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<SyncSettings, T>) -> Binding<T> {
        Binding(
            get: { vm.settings[keyPath: keyPath] },
            set: { vm.settings[keyPath: keyPath] = $0 }
        )
    }
}
