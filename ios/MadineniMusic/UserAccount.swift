import SwiftUI
import Security
import AuthenticationServices
import CryptoKit

struct SignInProviders: Decodable {
    struct Google: Decodable { let client_id: String }
    let apple: Bool
    let google: Google?
    let email: Bool
}

struct AccountSecurity: Decodable {
    let email_verified: Bool
    let has_password: Bool
    let providers: [String]
}

struct UserProfile: Codable {
    let id: String
    let email: String
    let name: String
}

@MainActor
final class UserAccount: ObservableObject {
    @Published private(set) var user: UserProfile?
    @Published private(set) var busy = false
    @Published var error: String?
    @Published var notice: String?
    @Published private(set) var providers: SignInProviders?
    @Published private(set) var security: AccountSecurity?
    /// Single-use value from the server; a new one is fetched after every attempt.
    @Published private(set) var nonce: String?
    weak var library: MusicLibrary?
    private var token: String?
    private var server: URL?

    private func keychainQuery(_ server: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "xyz.madineni.music.accounts",
         kSecAttrAccount as String: server.absoluteString]
    }

    func restore(serverText: String) async {
        guard !busy, let base = try? ServerAddress.parse(serverText), base.scheme == "https" else { return }
        if server == base, user != nil { return }
        server = base; user = nil; token = nil; error = nil
        var query = keychainQuery(base)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let saved = String(data: data, encoding: .utf8) else { return }
        token = saved; busy = true
        defer { busy = false }
        do {
            user = try await request("me", method: "GET").user
            await didSignIn()
        } catch { self.error = error.localizedDescription }
    }

    /// Call when the app returns to the foreground: the media cookie lasts 12 hours.
    func refreshSession() async {
        guard user != nil else { return }
        await refreshMediaCookie()
        await library?.syncAccount()
    }

    func loadProviders(serverText: String) async {
        guard let base = try? ServerAddress.parse(serverText), base.scheme == "https" else { providers = nil; return }
        server = base
        providers = try? await fetch("providers", as: SignInProviders.self)
        await renewNonce()
    }

    private func renewNonce() async {
        nonce = nil
        guard user == nil || security?.has_password == false || security?.providers.contains("apple") == true,
              providers?.apple == true || providers?.google != nil else { return }
        struct Nonce: Decodable { let nonce: String }
        nonce = try? await fetch("nonce", method: "POST", as: Nonce.self).nonce
    }

    func configureApple(_ request: ASAuthorizationAppleIDRequest) {
        request.requestedScopes = [.fullName, .email]
        request.nonce = nonce.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
    }

    /// Returns the fields the server needs to check an Apple sign-in, or nil if it was cancelled or failed.
    func appleProof(_ result: Result<ASAuthorization, Error>) -> [String: String]? {
        switch result {
        case .failure(let failure):
            if (failure as? ASAuthorizationError)?.code != .canceled { error = failure.localizedDescription }
        case .success(let authorization):
            if let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
               let data = credential.identityToken, let idToken = String(data: data, encoding: .utf8), let nonce {
                var proof = ["provider": "apple", "id_token": idToken, "nonce": nonce]
                if let code = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) }) { proof["authorization_code"] = code }
                let name = [credential.fullName?.givenName, credential.fullName?.familyName].compactMap { $0 }.joined(separator: " ")
                if !name.isEmpty { proof["name"] = name }
                return proof
            }
            error = "Apple sign-in did not finish. Please try again."
        }
        return nil
    }

    /// Google sign-in in the system browser with PKCE; iOS client IDs have no secret.
    func googleProof(using webSession: WebAuthenticationSession) async -> [String: String]? {
        guard let clientID = providers?.google?.client_id, let nonce else { return nil }
        let scheme = clientID.split(separator: ".").reversed().joined(separator: ".")
        let redirect = scheme + ":/oauth2redirect"
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let verifier = base64URL(Data(bytes))
        let state = UUID().uuidString
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            .init(name: "client_id", value: clientID), .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"), .init(name: "scope", value: "openid email profile"),
            .init(name: "nonce", value: nonce), .init(name: "state", value: state),
            .init(name: "code_challenge", value: base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))),
            .init(name: "code_challenge_method", value: "S256")
        ]
        do {
            let callback = try await webSession.authenticate(using: components.url!, callbackURLScheme: scheme)
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard items.first(where: { $0.name == "state" })?.value == state,
                  let code = items.first(where: { $0.name == "code" })?.value else {
                throw AccountError.message("Google sign-in did not finish. Please try again.")
            }
            var form = URLComponents()
            form.queryItems = [.init(name: "client_id", value: clientID), .init(name: "code", value: code),
                               .init(name: "code_verifier", value: verifier), .init(name: "redirect_uri", value: redirect),
                               .init(name: "grant_type", value: "authorization_code")]
            var exchange = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
            exchange.httpMethod = "POST"
            exchange.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            exchange.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
            let (data, _) = try await URLSession.shared.data(for: exchange)
            struct Tokens: Decodable { let id_token: String }
            let tokens = try JSONDecoder().decode(Tokens.self, from: data)
            return ["provider": "google", "id_token": tokens.id_token, "nonce": nonce]
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin { self.error = error.localizedDescription }
            return nil
        }
    }

    func signIn(proof: [String: String]) async {
        guard !busy, server != nil else { return }
        busy = true; error = nil; notice = nil
        defer { busy = false }
        do {
            token = nil; user = nil
            try await adopt(try await request("social", method: "POST", body: proof))
        } catch {
            self.error = error.localizedDescription
            await renewNonce()
        }
    }

    func forgotPassword(email: String) async {
        do {
            _ = try await request("password/forgot", method: "POST", body: ["email": email])
            error = nil; notice = "If that account exists, a reset link is on its way."
        } catch { self.error = error.localizedDescription }
    }

    func sendVerification() async {
        do {
            _ = try await request("verify/request", method: "POST")
            error = nil; notice = "Check your email for the confirmation link."
        } catch { self.error = error.localizedDescription }
    }

    private func adopt(_ response: Response) async throws {
        guard let server, let newToken = response.token else { throw AccountError.message("The server did not return a session.") }
        var query = keychainQuery(server)
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = Data(newToken.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
            throw AccountError.message("Could not securely save your session. Please try again.")
        }
        token = newToken; user = response.user
        await didSignIn()
    }

    private func didSignIn() async {
        guard let server, let token, let user else { return }
        security = try? await fetch("security", as: AccountSecurity.self)
        await refreshMediaCookie()
        library?.useAccount(.init(server: server, token: token, userID: user.id))
        // A private server refuses the catalog until there is a session.
        if let library, !library.hasLoaded { await library.connect(to: server.absoluteString) }
        await library?.syncAccount()
        await renewNonce()
    }

    /// The player and artwork loaders send cookies from the shared store.
    private func refreshMediaCookie() async {
        struct Media: Decodable { let token: String }
        guard let server, let host = server.host,
              let media = try? await fetch("media-token", as: Media.self),
              let cookie = HTTPCookie(properties: [
                .name: Self.mediaCookie, .value: media.token, .domain: host, .path: "/",
                .secure: "TRUE", .expires: Date().addingTimeInterval(12 * 3600)]) else { return }
        HTTPCookieStorage.shared.setCookie(cookie)
    }

    private static let mediaCookie = "__Secure-madineni_media"

    private func forgetSession() {
        if let server { SecItemDelete(keychainQuery(server) as CFDictionary) }
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == Self.mediaCookie {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        token = nil; user = nil; security = nil
    }

    func submit(serverText: String, name: String, email: String, password: String, register: Bool) async {
        guard !busy else { return }
        if register && !(8...12).contains(password.utf16.count) {
            error = "Use a password between 8 and 12 characters."
            return
        }
        busy = true; error = nil
        defer { busy = false }
        do {
            let base = try ServerAddress.parse(serverText)
            guard base.scheme == "https" else { throw AccountError.message("Use an HTTPS server to sign in securely.") }
            server = base; token = nil; user = nil; notice = nil
            let response = try await request(register ? "register" : "login", method: "POST",
                                             body: ["name": name, "email": email, "password": password])
            try await adopt(response)
        } catch { self.error = error.localizedDescription }
    }

    func updateName(_ name: String) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do { user = try await request("me", method: "PATCH", body: ["name": name]).user }
        catch { self.error = error.localizedDescription }
    }

    func signOut() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            _ = try await request("logout", method: "POST")
            forgetSession()
            library?.signedOut()
            await renewNonce()
        } catch { self.error = error.localizedDescription }
    }

    /// `proof` is a password, or a fresh Apple/Google sign-in for accounts without one.
    func deleteAccount(proof: [String: String]) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            _ = try await request("me", method: "DELETE", body: proof)
            forgetSession()
            library?.signedOut()
            await renewNonce()
        } catch {
            self.error = error.localizedDescription
            await renewNonce()
        }
    }

    private struct Response: Decodable { let user: UserProfile?; let token: String? }
    private struct Failure: Decodable { let error: String }
    private func request(_ path: String, method: String, body: [String: String]? = nil) async throws -> Response {
        let data = try await send(path, method: method, body: body)
        // 202 and 204 replies carry no user.
        if data.isEmpty { return Response(user: nil, token: nil) }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private func fetch<T: Decodable>(_ path: String, method: String = "GET", as type: T.Type) async throws -> T {
        try JSONDecoder().decode(type, from: try await send(path, method: method, body: nil))
    }

    private func send(_ path: String, method: String, body: [String: String]?) async throws -> Data {
        guard let server else { throw AccountError.message("Select a server first.") }
        var request = URLRequest(url: server.appendingPathComponent("api/auth/" + path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Never forward account credentials through an HTTP redirect.
        let session = URLSession(configuration: .ephemeral, delegate: AccountRedirectPolicy(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AccountError.message("Invalid account response.") }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401, token != nil {
                forgetSession(); library?.signedOut()
            }
            throw AccountError.message((try? JSONDecoder().decode(Failure.self, from: data).error) ?? "Account service unavailable (HTTP \(http.statusCode)).")
        }
        return data
    }
}

private enum AccountError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

private final class AccountRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct UserAccountPanel: View {
    @EnvironmentObject private var library: MusicLibrary
    @EnvironmentObject private var player: MusicPlayer
    @EnvironmentObject private var account: UserAccount
    @Environment(\.webAuthenticationSession) private var webSession
    @State private var register = false
    @State private var name = ""
    @State private var email = ""
    @State private var password = ""
    @State private var confirmDelete = false
    @State private var deletePassword = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let user = account.user {
                Text(user.name).font(.title2.bold())
                Text(user.email).foregroundStyle(.secondary)
                TextField("Display name", text: $name).textContentType(.name)
                Button("Save name") { Task { await account.updateName(name) } }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Sign out", role: .destructive) {
                    Task { await account.signOut(); if account.user == nil { player.clear() } }
                }
                Text("Favorites, history and playlists are private to your account.").font(.caption).foregroundStyle(.secondary)
                if account.security?.email_verified == false, account.providers?.email == true {
                    Button("Verify my email") { Task { await account.sendVerification() } }
                }
                // Signing in with Apple again lets the server revoke the Apple grant on deletion.
                if account.security?.has_password == false || account.security?.providers.contains("apple") == true {
                    Text("To delete this account, sign in once more. This is permanent and removes everything saved in it.")
                        .font(.caption).foregroundStyle(.secondary)
                    providerButtons { proof in
                        await account.deleteAccount(proof: proof)
                        if account.user == nil { player.clear() }
                    }
                } else {
                Button("Delete account", role: .destructive) { confirmDelete = true }
                    .alert("Delete your account?", isPresented: $confirmDelete) {
                        SecureField("Current password", text: $deletePassword)
                        Button("Delete permanently", role: .destructive) {
                            let entered = deletePassword
                            deletePassword = ""
                            Task { await account.deleteAccount(proof: ["password": entered]); if account.user == nil { player.clear() } }
                        }
                        Button("Cancel", role: .cancel) { deletePassword = "" }
                    } message: {
                        Text("This permanently removes your account and everything saved in it.")
                    }
                }
            } else {
                Text(register ? "Create your account" : "Sign in").font(.title2.bold())
                providerButtons { proof in
                    // The server asks for the password before linking a provider to an existing account.
                    var proof = proof
                    if !password.isEmpty { proof["password"] = password }
                    await account.signIn(proof: proof)
                    if account.user != nil { password = "" }
                }
                if register { TextField("Name", text: $name).textContentType(.name) }
                TextField("Email", text: $email).keyboardType(.emailAddress).textContentType(.username)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(register ? "Password (8–12 characters)" : "Password", text: $password)
                    .textContentType(register ? .newPassword : .password)
                Button(register ? "Create account" : "Sign in") {
                    Task {
                        await account.submit(serverText: library.server?.absoluteString ?? library.serverText,
                                             name: name, email: email, password: password, register: register)
                        password = ""
                        name = account.user?.name ?? name
                    }
                }.buttonStyle(.borderedProminent).disabled(email.isEmpty || password.isEmpty || (register && name.isEmpty))
                if !register, account.providers?.email == true {
                    Button("Forgot password?") { Task { await account.forgotPassword(email: email) } }.disabled(email.isEmpty)
                }
                Button(register ? "Already registered? Sign in" : "New here? Create an account") {
                    register.toggle(); password = ""; account.error = nil
                }
            }
            if account.busy { ProgressView() }
            if let notice = account.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if let error = account.error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
        .disabled(account.busy)
        .task(id: library.server?.absoluteString ?? library.serverText) {
            let text = library.server?.absoluteString ?? library.serverText
            await account.restore(serverText: text)
            await account.loadProviders(serverText: text)
            name = account.user?.name ?? ""
        }
    }

    @ViewBuilder
    private func providerButtons(_ finish: @escaping ([String: String]) async -> Void) -> some View {
        if account.providers?.apple == true {
            SignInWithAppleButton(.continue) { account.configureApple($0) } onCompletion: { result in
                if let proof = account.appleProof(result) { Task { await finish(proof) } }
            }
            .signInWithAppleButtonStyle(.white).frame(height: 46).disabled(account.nonce == nil)
        }
        if account.providers?.google != nil {
            Button("Continue with Google") {
                Task { if let proof = await account.googleProof(using: webSession) { await finish(proof) } }
            }
            .buttonStyle(.bordered).frame(maxWidth: .infinity).disabled(account.nonce == nil)
        }
    }
}

