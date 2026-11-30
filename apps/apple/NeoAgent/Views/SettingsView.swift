import AgentAPI
import ChatCore
import SwiftUI
import Tailnet

struct SettingsView: View {
    let store: ChatStore
    let client: AgentClient
    @Environment(TailnetService.self) private var tailnet
    @Environment(PushCenter.self) private var push
    @Environment(\.dismiss) private var dismiss
    @State private var autoApproveConfirmationVersion: String?
    @State private var confirmingPixelInput = false
    @State private var loggingOut = false
    /// The desktop didn't confirm it stopped notifying this device.
    @State private var stillRegistered = false
    /// A setting that didn't save (the chat's own alert can't show over this sheet).
    @State private var problem: String?
    /// A model picked whose provider has no key yet: its key is asked for first.
    @State private var needsKey: KeyFirst?
    /// Light (the default), Dark, or as the system is set: this device only.
    @AppStorage(Appearance.key) private var appearance = Appearance.light
    private let autoApproveDescription = "Eligible shell commands and schedules can run without asking. Browser and app changes, saved keys, direct internet access, and changes to the proxy allowlist still require approval. So do commands flagged for possible data transfer after reading outside content."
    private let pixelInputDescription = "For desktop apps that don't show the agent their buttons and fields, like drawing canvases: it looks at screenshots of the desktop and asks before clicking at points. Web pages never need it."
    private let effortDescription = "How hard the model works on each step. Lower is faster and costs less; higher is more thorough on hard tasks. It applies to the tasks you start from now on."
    private let checkpointsDescription = "Every step re-reads the whole task so far. With this on, the agent writes notes when a task gets long, and the earlier pages and output are left out of what it re-reads; it can still search them. Long tasks cost less. It applies to the tasks you start from now on."
    private let pixelInputCost = "It costs more: each screenshot adds about 1,500 tokens to every later step of the task, so tasks that use it can cost several times as much. Only Claude and Kimi-K3 get screenshots."

    var body: some View {
        GroupedList {
            if let status = store.status {
                Section {
                    Picker(
                        "Model",
                        selection: Binding(
                            get: { status.settings.model },
                            set: { model in pick(model, status) })
                    ) {
                        if let providers = status.modelProviders {
                            // agentd 0.20.0: every provider's models; one
                            // without a key asks for it when picked.
                            ForEach(providers) { provider in
                                Section(provider.name) {
                                    ForEach(provider.models, id: \.self) { model in
                                        Text(provider.hasKey ? shortName(model) : "\(shortName(model)) · needs a key")
                                            .tag(model)
                                    }
                                }
                            }
                        } else {
                            ForEach(status.knownModels, id: \.self) { Text(shortName($0)).tag($0) }
                        }
                    }
                    if status.modelProviders != nil {
                        NavigationLink {
                            ModelKeysView(store: store, client: client)
                        } label: {
                            LabeledContent("Model keys") {
                                if let needed = status.needsModelKey {
                                    Text("\(needed.name) needs one").foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    Toggle(
                        "Browser actions",
                        isOn: Binding(
                            get: { status.settings.allowActions },
                            set: { allow in
                                Task { problem = await store.updateSettings(allowActions: allow, client: client) }
                            })
                    )
                    Toggle(
                        "Auto approve",
                        isOn: Binding(
                            get: { status.settings.autoApprove },
                            set: { on in
                                if on {
                                    autoApproveConfirmationVersion = status.settings.autoApproveVersion
                                } else {
                                    setAutoApprove(false, version: status.settings.autoApproveVersion)
                                }
                            })
                    )
                    .disabled(!status.settings.autoApprove && status.settings.autoApproveVersion == nil)
                    .confirmationDialog(
                        "Turn on Auto approve?",
                        isPresented: Binding(
                            get: { autoApproveConfirmationVersion != nil },
                            set: { if !$0 { autoApproveConfirmationVersion = nil } }),
                        titleVisibility: .visible,
                        presenting: autoApproveConfirmationVersion
                    ) { version in
                        Button("Turn on", role: .destructive) { setAutoApprove(true, version: version) }
                        Button("Cancel", role: .cancel) {}
                    } message: { _ in
                        Text(autoApproveDescription)
                    }
                    LabeledContent("agentd", value: status.version)
                } header: {
                    Text("Agent")
                } footer: {
                    Text(autoApproveDescription).sectionFooter()
                }
                // agentd 0.27.0, for a model that takes an effort.
                if let automatic = status.settings.effortDefault {
                    Section {
                        Picker(
                            "Effort",
                            selection: Binding(
                                get: { status.settings.effort },
                                set: { effort in
                                    Task { problem = await store.updateSettings(effort: effort, client: client) }
                                })
                        ) {
                            Text("Automatic (\(automatic))").tag("auto")
                            Text("Low").tag("low")
                            Text("Medium").tag("medium")
                            Text("High").tag("high")
                        }
                    } footer: {
                        Text(effortDescription).sectionFooter()
                    }
                }
                // agentd 0.28.0.
                if let checkpoints = status.settings.checkpoints {
                    Section {
                        Toggle(
                            "Checkpoints on long tasks",
                            isOn: Binding(
                                get: { checkpoints },
                                set: { on in
                                    Task { problem = await store.updateSettings(checkpoints: on, client: client) }
                                })
                        )
                    } footer: {
                        Text(checkpointsDescription).sectionFooter()
                    }
                }
                if status.settings.pixelInputAvailable {
                    Section {
                        Toggle(
                            "Pixel input",
                            isOn: Binding(
                                get: { status.settings.pixelInput },
                                set: { on in
                                    if on {
                                        confirmingPixelInput = true
                                    } else {
                                        Task { problem = await store.updateSettings(pixelInput: false, client: client) }
                                    }
                                })
                        )
                        .confirmationDialog(
                            "Turn on Pixel input?", isPresented: $confirmingPixelInput, titleVisibility: .visible
                        ) {
                            Button("Turn on") {
                                Task { problem = await store.updateSettings(pixelInput: true, client: client) }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text(pixelInputCost)
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(pixelInputDescription)
                            Label(pixelInputCost, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.amber)
                        }
                        .sectionFooter()
                    }
                }
            }
            if store.conversationsAvailable == true {
                Section {
                    NavigationLink {
                        UsageView(store: store, client: client)
                    } label: {
                        LabeledContent("Usage") {
                            if let spent = store.status?.budget?.spent {
                                Text("\(Money.text(spent)) this month").monospacedDigit()
                            }
                        }
                    }
                } footer: {
                    Text("What the model calls cost, and a monthly budget.").sectionFooter()
                }
            }
            // The agent on screen's own (docs/project-agents.md).
            let scoped = client.scoped(to: store.agent)
            let agent = store.agent == AgentInfo.main ? nil : store.currentAgent
            Section {
                NavigationLink("Memory") { MemoryView(client: scoped) }
                NavigationLink("Schedules") { SchedulesView(client: scoped) }
                NavigationLink("Keys & tokens") { SecretsView(client: scoped) }
            } header: {
                if let agent { Text(agent.name) }
            } footer: {
                if let agent {
                    Text("What \(agent.name) remembers between its conversations, the tasks it runs on its own, and the keys it can use without seeing them: its own, apart from the main agent's and the other agents'.").sectionFooter()
                } else {
                    Text("What the agent remembers between conversations, the tasks it runs on its own, and the keys it can use without seeing them.").sectionFooter()
                }
            }
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("On this \(Device.noun) only.").sectionFooter()
            }
            Section("Desktop") {
                LabeledContent("Name", value: store.status?.desktop ?? "…")
                LabeledContent("Address", value: client.baseURL.host() ?? "")
            }
            Section("Tailscale") {
                LabeledContent("Signed in as", value: tailnet.status?.loginName ?? "…")
                LabeledContent("This device", value: tailnet.status?.selfNode?.hostName ?? "…")
                Button(role: .destructive) {
                    logOut()
                } label: {
                    HStack {
                        Text(loggingOut ? "Logging out…" : "Log out of Tailscale")
                        if loggingOut {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(loggingOut)
            }
            .alert(
                "Notifications may continue",
                // However it's dismissed, signing out goes on.
                isPresented: Binding(
                    get: { stillRegistered },
                    set: { shown in
                        guard !shown, stillRegistered else { return }
                        stillRegistered = false
                        Task { await finishLogOut() }
                    })
            ) {
                Button("Log Out") {}
            } message: {
                Text("Your desktop didn't confirm that it stopped notifying this device. It may keep sending notifications here until you remove this device in the web app, under Settings → Notifications.")
            }
        }
        .navigationTitle("Settings")
        .inlineTitle()
        .sheet(item: $needsKey) { pending in
            NavigationStack {
                ModelKeySheet(
                    provider: pending.provider, store: store, client: client,
                    reason: "\(shortName(pending.model)) needs your \(pending.provider.keyLabel)."
                ) {
                    problem = await store.updateSettings(model: pending.model, client: client)
                }
            }
            .macSheetSize(height: 320)
        }
        .toolbar { Button("Done") { dismiss() }.disabled(loggingOut) }
        // Signing out finishes here (its warning shows on this sheet).
        .interactiveDismissDisabled(loggingOut)
        .alert(
            "Settings",
            isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(problem ?? "")
        }
    }

    private func setAutoApprove(_ enabled: Bool, version: String?) {
        Task { problem = await store.setAutoApprove(enabled, expectedVersion: version, client: client) }
    }

    /// Stops this device's notifications first (bounded, so an unreachable
    /// desktop doesn't hold it up), then signs out of the tailnet.
    private func logOut() {
        loggingOut = true
        Task {
            if await push.revokeBeforeLogout(on: client) {
                await finishLogOut()
            } else {
                stillRegistered = true
            }
        }
    }

    private func finishLogOut() async {
        dismiss()
        await tailnet.logOut()
        push.finishLogout()
    }

    private func shortName(_ model: String) -> String {
        ModelName.display(model)
    }

    /// Switches the model, or first asks for its provider's key when the
    /// desktop has none (agentd would refuse the switch).
    private func pick(_ model: String, _ status: AgentStatus) {
        if let provider = status.provider(of: model), !provider.hasKey {
            needsKey = KeyFirst(model: model, provider: provider.ref)
        } else {
            Task { problem = await store.updateSettings(model: model, client: client) }
        }
    }
}

/// A model to switch to once its provider's key is saved.
private struct KeyFirst: Identifiable {
    let model: String
    let provider: ProviderRef
    var id: String { model }
}
