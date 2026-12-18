import SwiftUI

struct AccountFeedback: View {
    @EnvironmentObject private var account: AccountSyncController
    var body: some View {
        if let message = account.problem ?? account.notice {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: account.problem == nil ? "info.circle" : "exclamationmark.triangle")
                Text(message).frame(maxWidth: .infinity, alignment: .leading)
                Button { account.clearFeedback() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss message")
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(account.problem == nil ? Ink.primary : Color.red)
            .padding(14).obsidianPanel(radius: 14)
        }
    }
}

struct HandleField: View {
    @Binding var handle: String
    var body: some View {
        HStack(spacing: 3) {
            Text("@").foregroundStyle(Ink.secondary)
            TextField("handle", text: $handle)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onChange(of: handle) { _, value in handle = UserProfile.sanitize(value) }
        }.accountField()
    }
}

extension View {
    func accountField() -> some View {
        padding(.horizontal, 14).frame(minHeight: 48)
            .background(Ink.recessed, in: RoundedRectangle(cornerRadius: 13))
    }
}

struct AccountAuthView: View {
    @EnvironmentObject private var account: AccountSyncController
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var email = ""
    @State private var password = ""
    @State private var handle = ""
    @State private var displayName = ""
    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var name: String { displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var invalid: String? {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        if parts.count != 2 || parts[0].isEmpty || !parts[1].contains(".") || address.contains(" ") {
            return "Enter your email address."
        }
        if password.isEmpty { return "Enter your password." }
        if creating {
            if password.count < 6 { return "Use at least six characters for your password." }
            if handle.count < 3 { return "Use 3–24 letters, numbers or underscores for your handle." }
            if name.isEmpty { return "Add a display name." }
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image("SauceLogoCutout").resizable().scaledToFit().frame(width: 64, height: 64)
                    Text("Your music.\nYour devices.").font(.largeTitle.bold()).tracking(-1.3)
                    Text("Sync your library across devices and share selected tracks with collaborators.")
                        .font(.subheadline).foregroundStyle(Ink.secondary)
                    VStack(alignment: .leading, spacing: 14) {
                        Picker("Account", selection: $creating) {
                            Text("Sign In").tag(false)
                            Text("Create Account").tag(true)
                        }.pickerStyle(.segmented)
                        TextField("Email", text: $email)
                            .keyboardType(.emailAddress).textContentType(.emailAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().accountField()
                        SecureField("Password", text: $password)
                            .textContentType(creating ? .newPassword : .password).accountField()
                        if creating {
                            HandleField(handle: $handle)
                            TextField("Display name", text: $displayName).textContentType(.name).accountField()
                        }
                        if let invalid {
                            Text(invalid).font(.caption).foregroundStyle(Ink.secondary)
                        }
                        AccountFeedback()
                        Button {
                            Task {
                                await account.authenticate(email: address, password: password,
                                    handle: creating ? handle : nil, displayName: name)
                                password = ""
                                if account.session == nil && account.notice != nil { creating = false }
                            }
                        } label: {
                            if account.busy { ProgressView() }
                            else { Text(creating ? "Create Account" : "Sign In") }
                        }.buttonStyle(ActionStyle(light: true)).disabled(invalid != nil)
                    }.studioGlass().disabled(account.busy)
                    Text("Listening, Mix Mode and stem splitting always work offline.")
                        .font(.footnote).foregroundStyle(Ink.secondary)
                }.padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Ink.canvas)
            .navigationTitle("Account").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() }.disabled(account.busy) }
        }
        .onAppear { account.clearFeedback() }
        .onChange(of: account.session?.userId) { _, id in
            if id != nil { password = ""; dismiss() }
        }
        .interactiveDismissDisabled(account.busy)
        .presentationDragIndicator(.visible)
    }
}

struct AccountSettingsCard: View {
    @EnvironmentObject private var account: AccountSyncController
    @EnvironmentObject private var sync: SyncController
    @State private var auth = false
    @State private var signOut = false
    @State private var url = ""
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Account", systemImage: "person.crop.circle").font(.headline)
            if let profile = account.session {
                Text("@\(profile.handle)").font(.title2.bold())
                Text(profile.displayName)
                Text(profile.email).font(.subheadline).foregroundStyle(Ink.secondary)
                Button("Sign Out", role: .destructive) { signOut = true }
                    .disabled(account.busy || sync.busy)
            } else {
                Button("Sign In / Create Account") { auth = true }.buttonStyle(ActionStyle(light: true))
            }
            AccountFeedback()
            Divider()
            DisclosureGroup("Developer Backend Config") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Project URL").smallLabel()
                    TextField("HTTPS project URL", text: $url).keyboardType(.URL).accountField()
                    Text("Publishable Key").smallLabel()
                    TextField("sb_publishable_…", text: $key).accountField()
                    if account.session != nil {
                        Text("Sign out before changing servers.").font(.caption)
                    } else {
                        Text("Use only a trusted project. Never enter a secret or service key.").font(.caption)
                        HStack {
                            Button("Defaults") {
                                url = SupabaseConfig.defaultURL
                                key = SupabaseConfig.defaultAnonKey
                            }.buttonStyle(ActionStyle())
                            Button("Save") { account.configure(url: url, key: key) }.buttonStyle(ActionStyle(light: true))
                        }
                    }
                }
                .font(.footnote.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
                .disabled(account.session != nil || account.busy).padding(.top, 12)
            }.font(.subheadline)
        }
        .studioGlass()
        .onAppear { url = account.config.url; key = account.config.anonKey }
        .sheet(isPresented: $auth) { AccountAuthView() }
        .confirmationDialog("Sign out and stop account sync?", isPresented: $signOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await account.signOut() } }
        } message: { Text("Downloaded music stays on this device. Manual pairing remains available.") }
    }
}
