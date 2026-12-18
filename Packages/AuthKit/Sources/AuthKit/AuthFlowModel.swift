import SwiftUI
import CoreKit
import Observation

// MARK: - Auth Route

public enum AuthRoute: Hashable, Sendable {
    case signUp
    case logIn
    case verifyEmail
    case forgotPassword
}

// MARK: - Password Strength

public struct PasswordStrength: Equatable, Sendable {
    public let level: Level

    public enum Level: Int, Sendable {
        case weak = 0, fair, strong, veryStrong
    }

    public var fraction: Double {
        Double(level.rawValue + 1) / 4.0
    }

    public var label: String {
        switch level {
        case .weak:       return "Weak"
        case .fair:       return "Fair"
        case .strong:     return "Strong"
        case .veryStrong: return "Very strong"
        }
    }

    public var color: Color {
        switch level {
        case .weak:       return .red
        case .fair:       return .orange
        case .strong:     return .yellow
        case .veryStrong: return .green
        }
    }

    /// Evaluates password strength from character composition and length.
    public static func evaluate(_ password: String) -> PasswordStrength {
        let length = password.count
        guard length >= 6 else { return PasswordStrength(level: .weak) }

        let hasUppercase  = password.contains(where: \.isUppercase)
        let hasLowercase  = password.contains(where: \.isLowercase)
        let hasDigit      = password.contains(where: \.isNumber)
        let hasSpecial    = password.contains(where: { "!@#$%^&*()_+-=[]{}|;':\",./<>?".contains($0) })
        let mixCount = [hasUppercase, hasLowercase, hasDigit, hasSpecial].filter { $0 }.count

        if length >= 12 && mixCount >= 3 { return PasswordStrength(level: .veryStrong) }
        if length >= 8  && mixCount >= 2 { return PasswordStrength(level: .strong) }
        return PasswordStrength(level: .fair)
    }
}

// MARK: - AuthFlowModel

/// Navigation and form state for the auth flow.
///
/// Sign-up/reset operations use `AuthService`; every sign-in is committed by
/// the one shared `SessionManager`.
@Observable
@MainActor
public final class AuthFlowModel {

    // MARK: - Navigation

    public var navigationPath: [AuthRoute] = []

    // MARK: - Guest browse mode

    /// Optional context string set when the flow is triggered from an auth gate
    /// (e.g. "Sign up free to start reading"). `WelcomeView` renders it as a
    /// contextual prompt above the sign-in buttons.
    public var gateContext: String? = nil

    /// Called when the user taps "Browse without account" on `WelcomeView`.
    /// Wired by `AppRootView` to `AppModel.enterGuestMode()`.
    public var onBrowseAsGuest: (() -> Void)?

    // MARK: - Account lifecycle confirmation

    /// The plain confirmation for a lifecycle change the server confirmed just
    /// before this surface appeared — the terminal state of the delete and
    /// deactivate flows, which end here with the session gone.
    ///
    /// Taken once at construction: the account's own storage no longer exists by
    /// now, and a confirmation that came back on a later launch would be
    /// describing something that already finished.
    public private(set) var lifecycleNotice: AccountLifecycleNotice?

    /// Dismisses the confirmation once the user has seen it.
    public func dismissLifecycleNotice() {
        lifecycleNotice = nil
    }

    /// How many of the signed-out account's writes its sign-out kept on this
    /// device because they had not synced (WIPER, D2-UNSYNCED-SIGNOUT), taken
    /// once at construction. `nil` when the sign-out measured none: a zero is
    /// never shown.
    public private(set) var unsyncedRetainedWriteCount: Int?

    public func dismissUnsyncedRetentionWarning() {
        unsyncedRetainedWriteCount = nil
    }

    // MARK: - Loading / feedback

    public var isLoading = false
    public var toastMessage: String? = nil
    public var toastIsError = false

    // MARK: - Sign-up form

    public var signUpEmail = ""
    public var signUpPassword = ""
    public var signUpName = ""
    public var signUpPasswordStrength: PasswordStrength = PasswordStrength(level: .weak)

    // MARK: - Log-in form

    public var logInEmail = ""
    public var logInPassword = ""

    // MARK: - Verify-email form

    public var verifyCode = ""
    /// The username (email) waiting for a verification code. Durable through
    /// `pendingVerificationStore`: it survives relaunch and Back, and it clears on
    /// a confirmed code, a sign-in as that username, or an explicit dismiss.
    public private(set) var pendingUsername = ""

    /// True while Welcome must offer its one "Verify your email" entry.
    public var hasPendingVerification: Bool { !pendingUsername.isEmpty }

    // MARK: - Forgot-password form

    public var forgotEmail = ""
    public var resetCode = ""
    public var resetNewPassword = ""
    public var isResetCodeSent = false

    private let authService: AuthService
    private let sessionManager: SessionManager
    private let pendingVerificationStore: any PendingVerificationStoring

    public init(
        authService: AuthService,
        sessionManager: SessionManager,
        gateContext: String? = nil,
        lifecycleNoticeStore: any AccountLifecycleNoticeStoring
            = UserDefaultsAccountLifecycleNoticeStore(),
        pendingVerificationStore: any PendingVerificationStoring
            = UserDefaultsPendingVerificationStore()
    ) {
        self.authService = authService
        self.sessionManager = sessionManager
        self.gateContext = gateContext
        self.lifecycleNotice = lifecycleNoticeStore.takePending()
        self.unsyncedRetainedWriteCount = sessionManager.takeUnsyncedRetentionWarning()?.retainedWriteCount
        self.pendingVerificationStore = pendingVerificationStore
        self.pendingUsername = pendingVerificationStore.load() ?? ""
    }

    // MARK: - Navigation helpers

    public func navigate(to route: AuthRoute) {
        navigationPath.append(route)
    }

    public func popToRoot() {
        navigationPath = []
    }

    // MARK: - Sign up

    public func performSignUp() {
        Task { await _signUp() }
    }

    func _signUp() async {
        guard !signUpEmail.isEmpty, !signUpPassword.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let step = try await authService.signUp(
                username: signUpEmail,
                password: signUpPassword,
                email: signUpEmail,
                name: signUpName.isEmpty ? nil : signUpName
            )
            switch step {
            case .confirmationRequired:
                openVerification(for: signUpEmail)
            case .done:
                // Auto sign-in if pool skips verification
                try await sessionManager.signIn(username: signUpEmail, password: signUpPassword)
                clearPendingVerification(ifSignedInAs: signUpEmail)
            }
        } catch {
            showToast(userMessage(for: error), isError: true)
        }
    }

    // MARK: - Confirm email

    public func performConfirmEmail() {
        Task { await _confirmEmail() }
    }

    func _confirmEmail() async {
        guard verifyCode.count == 6, hasPendingVerification else { return }
        isLoading = true
        defer { isLoading = false }
        let username = pendingUsername
        do {
            try await authService.confirmSignUp(username: username, code: verifyCode)
        } catch {
            showToast(userMessage(for: error), isError: true)
            return
        }
        // Cognito has spent the code: from here the only way forward is signing
        // in, so nothing below may leave the reader on the code screen. The
        // record goes now; the name stays on screen while the sign-in runs.
        pendingVerificationStore.clear()
        defer { clearPendingVerification() }
        guard let password = heldPassword(for: username) else {
            routeToLogIn(verifiedEmail: username)
            return
        }
        do {
            // Auto sign-in after verification so the user lands directly in the app.
            try await sessionManager.signIn(username: username, password: password)
        } catch {
            routeToLogIn(verifiedEmail: username)
        }
    }

    public func performResendCode() {
        Task { await _resendCode() }
    }

    func _resendCode() async {
        guard hasPendingVerification else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            try await authService.resendCode(username: pendingUsername)
            showToast(String(localized: "Code resent to \(pendingUsername)."), isError: false)
        } catch {
            showToast(userMessage(for: error), isError: true)
        }
    }

    /// Opens the code screen for the pending username, from Welcome's entry.
    public func openPendingVerification() {
        guard hasPendingVerification else { return }
        verifyCode = ""
        navigationPath.append(.verifyEmail)
    }

    /// Drops the pending verification on the reader's explicit request.
    public func dismissPendingVerification() {
        clearPendingVerification()
    }

    private func openVerification(for username: String) {
        pendingVerificationStore.save(username: username)
        pendingUsername = username
        openPendingVerification()
    }

    private func clearPendingVerification() {
        pendingVerificationStore.clear()
        pendingUsername = ""
        verifyCode = ""
    }

    private func clearPendingVerification(ifSignedInAs username: String) {
        guard username.caseInsensitiveCompare(pendingUsername) == .orderedSame else { return }
        clearPendingVerification()
    }

    /// The password typed this session for exactly this username, if any. Only
    /// these in-memory fields ever hold it, so after a relaunch there is none.
    private func heldPassword(for username: String) -> String? {
        if username == signUpEmail, !signUpPassword.isEmpty { return signUpPassword }
        if username == logInEmail, !logInPassword.isEmpty { return logInPassword }
        return nil
    }

    private func routeToLogIn(verifiedEmail email: String) {
        logInEmail = email
        navigationPath = [.logIn]
        showToast(String(localized: "Your email is verified. Log in to continue."), isError: false)
    }

    // MARK: - Log in

    public func performLogIn() {
        Task { await _logIn() }
    }

    func _logIn() async {
        guard !logInEmail.isEmpty, !logInPassword.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            try await sessionManager.signIn(username: logInEmail, password: logInPassword)
            clearPendingVerification(ifSignedInAs: logInEmail)
        } catch let error as AppError where error.isUserNotConfirmed {
            openVerification(for: logInEmail)
            showToast(userMessage(for: error), isError: false)
        } catch {
            showToast(userMessage(for: error), isError: true)
        }
    }

    // MARK: - Federated sign-in (Apple, Google)

    /// The external providers this build offers, Apple first. Empty, and so
    /// drawn as nothing, until the hosted UI is configured (OD-12).
    public var federatedProviders: [AuthProvider] { authService.federatedSignIn.providers }

    public func performFederatedSignIn(_ provider: AuthProvider) {
        Task { await _federatedSignIn(provider) }
    }

    func _federatedSignIn(_ provider: AuthProvider) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            // A closed web sheet is not a failure: no toast, nothing changed.
            guard try await sessionManager.signIn(with: provider) else { return }
            if let email = sessionManager.currentIdentity?.email {
                clearPendingVerification(ifSignedInAs: email)
            }
        } catch where error.isCancellation {
            return
        } catch {
            showToast(userMessage(for: error), isError: true)
        }
    }

    // MARK: - Forgot password

    public func performForgotPasswordRequest() {
        Task {
            guard !forgotEmail.isEmpty else { return }
            isLoading = true
            defer { isLoading = false }
            do {
                try await authService.forgotPassword(username: forgotEmail)
                isResetCodeSent = true
            } catch {
                showToast(userMessage(for: error), isError: true)
            }
        }
    }

    public func performConfirmPasswordReset() {
        Task {
            guard !resetCode.isEmpty, !resetNewPassword.isEmpty else { return }
            isLoading = true
            defer { isLoading = false }
            do {
                try await authService.confirmForgotPassword(
                    username: forgotEmail,
                    newPassword: resetNewPassword,
                    code: resetCode
                )
                showToast("Password reset. Please log in.", isError: false)
                popToRoot()
                // Navigate to log-in with email pre-filled
                logInEmail = forgotEmail
                navigate(to: .logIn)
            } catch {
                showToast(userMessage(for: error), isError: true)
            }
        }
    }

    // MARK: - Reactive helpers

    /// Updates `signUpPasswordStrength` — call from `onChange(of: signUpPassword)`.
    public func updatePasswordStrength() {
        signUpPasswordStrength = PasswordStrength.evaluate(signUpPassword)
    }

    // MARK: - Validation

    public nonisolated static func isValidEmail(_ email: String) -> Bool {
        let regex = /^[A-Z0-9a-z._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$/
        return email.wholeMatch(of: regex) != nil
    }

    // MARK: - Private helpers

    private func showToast(_ message: String, isError: Bool) {
        toastMessage = message
        toastIsError = isError
        Task {
            try? await Task.sleep(for: .seconds(4))
            if toastMessage == message { toastMessage = nil }
        }
    }

    private func userMessage(for error: Error) -> String {
        (error as? AppError)?.errorDescription
            ?? error.localizedDescription
    }
}
