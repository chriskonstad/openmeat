import SwiftUI

struct LoginView: View {
    @Environment(AppModel.self) private var model
    @State private var apiKey = ""

    private var trimmedKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("OpenMEAT").font(.largeTitle.bold())
                        Text("UNOFFICIAL COMPANION APP")
                            .font(.caption.bold())
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("login.unofficial")
                        Text("Connect with a ThermoWorks Integrations API key to see your RFX probes. OpenMEAT is not made by, affiliated with, or endorsed by ThermoWorks.")
                            .foregroundStyle(.secondary)
                    }
                    .listRowBackground(Color.clear)
                }
                Section {
                    SecureField("API key (twk_…)", text: $apiKey)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier(AccessibilityID.Login.apiKey)
                } footer: {
                    Text("Create a read-only key in ThermoWorks Cloud → Account → Integrations. The full key is shown once; paste it here.")
                }
                if let error = model.signInError {
                    Text(error)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(AccessibilityID.Login.error)
                }
                Section {
                    Button {
                        Task { await model.connect(apiKey: apiKey) }
                    } label: {
                        if model.phase == .signingIn {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            Text("Connect").frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(trimmedKey.isEmpty || model.phase == .signingIn)
                    .accessibilityIdentifier(AccessibilityID.Login.connect)
                }
                Section {
                    Button("Try demo mode (simulated probes)") { model.enterDemo() }
                        .accessibilityIdentifier(AccessibilityID.Login.demo)
                } footer: {
                    Text("OpenMEAT is an unofficial, open-source app and is not affiliated with ThermoWorks. Use the ThermoWorks app to pair and configure probes.")
                }
            }
        }
    }
}
