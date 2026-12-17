import SwiftUI

/// Sign-in: the server address, then Quick Connect (a code to approve from a phone, no typing) or a
/// user name and password.
struct SignInView: View {
    @Environment(AppState.self) private var appState
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var quickConnectCode: String?
    @State private var message: String?
    @State private var isWorking = false
    @State private var pollTask: Task<Void, Never>?
    @FocusState private var focus: Field?

    enum Field: Hashable { case server, quickConnect, username, password, signIn }

    var body: some View {
        HStack(alignment: .center, spacing: 120) {
            VStack(alignment: .leading, spacing: 24) {
                Image(systemName: "play.tv.fill")
                    .font(.system(size: 120, weight: .regular))
                    .foregroundStyle(.white)
                Text("Sign In to Jellyfin")
                    .font(.system(size: 57, weight: .bold))
                Text("Connect to your server to see your movies and shows.")
                    .font(.body)
                    .foregroundStyle(TVStyle.textSecondary)
                if let code = quickConnectCode {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Quick Connect code")
                            .font(.callout)
                            .foregroundStyle(TVStyle.textSecondary)
                        Text(code)
                            .font(.system(size: 96, weight: .bold, design: .monospaced))
                            .kerning(12)
                        Text("In Jellyfin on your phone or computer, open your profile, choose Quick Connect, and enter this code.")
                            .font(.callout)
                            .foregroundStyle(TVStyle.textSecondary)
                            .frame(maxWidth: 640, alignment: .leading)
                    }
                    .padding(.top, 20)
                }
            }
            .frame(width: 700, alignment: .leading)

            VStack(alignment: .leading, spacing: 20) {
                TextField("Server Address", text: $server)
                    .urlEntry()
                    .focused($focus, equals: .server)
                Button(quickConnectCode == nil ? "Use Quick Connect" : "Cancel Quick Connect") {
                    quickConnectCode == nil ? startQuickConnect() : stopQuickConnect()
                }
                .buttonStyle(.pillPrimary)
                .focused($focus, equals: .quickConnect)
                .disabled(quickConnectCode == nil && (isWorking || !hasServer))
                Text("Or sign in with your user name and password.")
                    .font(.callout)
                    .foregroundStyle(TVStyle.textTertiary)
                    .padding(.top, 20)
                TextField("User Name", text: $username)
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focus, equals: .username)
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                Button("Sign In") { Task { await signInWithPassword() } }
                    .buttonStyle(.pill)
                    .focused($focus, equals: .signIn)
                    .disabled(!hasServer || username.isEmpty || isWorking)
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .frame(maxWidth: 700, alignment: .leading)
                }
            }
            .frame(width: 760)
        }
        .padding(.horizontal, TVStyle.edge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .defaultFocus($focus, .server)
        .onDisappear { pollTask?.cancel() }
        // Back during Quick Connect cancels it instead of leaving the app.
        .onExitCommand(perform: quickConnectCode == nil ? nil : { stopQuickConnect() })
    }

    private var hasServer: Bool {
        !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func client() -> JellyfinClient {
        JellyfinClient(baseURL: server, session: nil, deviceId: appState.deviceId)
    }

    private func signInWithPassword() async {
        isWorking = true
        message = nil
        defer { isWorking = false }
        let client = client()
        do {
            let auth = try await client.authenticate(username: username, password: password)
            await finish(client, auth)
        } catch JellyfinError.unauthorized {
            message = "That user name and password didn't work."
        } catch {
            message = JellyfinError.viewerMessage(for: error, host: client.host)
        }
    }

    private func startQuickConnect() {
        message = nil
        isWorking = true
        let client = client()
        pollTask?.cancel()
        pollTask = Task {
            defer { isWorking = false }
            do {
                guard try await client.quickConnectEnabled() else {
                    message = "Quick Connect is turned off on this server. Sign in with your password."
                    return
                }
                var state = try await client.quickConnectInitiate()
                quickConnectCode = state.code
                while !state.authenticated {
                    try await Task.sleep(for: .seconds(2))
                    state = try await client.quickConnectState(secret: state.secret)
                }
                let auth = try await client.authenticateWithQuickConnect(secret: state.secret)
                await finish(client, auth)
            } catch is CancellationError {
            } catch {
                quickConnectCode = nil
                message = JellyfinError.viewerMessage(for: error, host: client.host)
            }
        }
    }

    private func stopQuickConnect() {
        pollTask?.cancel()
        pollTask = nil
        quickConnectCode = nil
        isWorking = false
    }

    private func finish(_ client: JellyfinClient, _ auth: AuthenticationResult) async {
        await appState.signIn(ServerSession(
            serverURL: client.baseURL, userId: auth.user.id, userName: auth.user.name, token: auth.accessToken
        ))
    }
}
