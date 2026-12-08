import SwiftUI

/// Email and password sign-in, create-account and password-reset form, shown
/// as a sheet from `SignInView`. Signing in changes the auth state, which
/// swaps the whole sign-in screen out, so this view never dismisses itself on
/// success.
struct EmailSignInView: View {

    enum Mode: String, CaseIterable, Identifiable {
        case signIn = "Sign in"
        case create = "Create account"
        var id: String { rawValue }
    }

    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss

    @State private var mode: Mode = .signIn
    @State private var email = ""
    @State private var password = ""
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var notice: String?
    @FocusState private var focus: Field?

    private enum Field { case email, password }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.appBackground.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: Spacing.m) {
                        Picker("Mode", selection: $mode) {
                            ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: mode) { _, _ in errorMessage = nil; notice = nil }

                        VStack(spacing: Spacing.s) {
                            field {
                                TextField("Email", text: $email)
                                    .textContentType(.username)
                                    .keyboardType(.emailAddress)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.next)
                                    .focused($focus, equals: .email)
                                    .onSubmit { focus = .password }
                            }
                            field {
                                SecureField(mode == .create ? "Password (\(EmailCredentials.minimumPasswordLength)+ characters)" : "Password",
                                            text: $password)
                                    .textContentType(mode == .create ? .newPassword : .password)
                                    .submitLabel(.go)
                                    .focused($focus, equals: .password)
                                    .onSubmit(submit)
                            }
                        }

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.captionText)
                                .foregroundStyle(Color.accentWarm)
                                .multilineTextAlignment(.center)
                                .accessibilityIdentifier("email-auth-error")
                        }
                        if let notice {
                            Text(notice)
                                .font(.captionText)
                                .foregroundStyle(Color.textSecondary)
                                .multilineTextAlignment(.center)
                        }

                        Button(action: submit) {
                            Group {
                                if isWorking { ProgressView() } else { Text(mode.rawValue) }
                            }
                            .font(.uiBody.weight(.semibold))
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(RoundedRectangle(cornerRadius: CornerRadius.medium).fill(Color.accentWarm))
                        }
                        .buttonStyle(.plain)
                        .disabled(isWorking || email.isEmpty || password.isEmpty)
                        .opacity(isWorking || email.isEmpty || password.isEmpty ? 0.5 : 1)
                        .accessibilityIdentifier("email-auth-submit")

                        if mode == .signIn {
                            Button("Forgot password?", action: resetPassword)
                                .font(.captionText)
                                .foregroundStyle(Color.textSecondary)
                                .disabled(isWorking)
                        }
                    }
                    .padding(.horizontal, Spacing.l)
                    .padding(.top, Spacing.l)
                }
            }
            .navigationTitle("Continue with email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isWorking)
                }
            }
            .onAppear { focus = .email }
        }
    }

    // MARK: - Pieces

    private func field<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(.uiBody)
            .foregroundStyle(Color.textPrimary)
            .padding(.horizontal, Spacing.m)
            .frame(minHeight: 50)
            .background(RoundedRectangle(cornerRadius: CornerRadius.medium).fill(Color.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium).strokeBorder(Color.line, lineWidth: 1))
    }

    // MARK: - Actions

    private func submit() {
        guard !isWorking else { return }
        let problem = mode == .create
            ? EmailCredentials.createProblem(email: email, password: password)
            : EmailCredentials.signInProblem(email: email, password: password)
        if let problem { errorMessage = problem.localizedDescription; return }
        let (mode, email, password) = (mode, email, password)
        perform {
            if mode == .create {
                try await services.auth.createAccount(email: email, password: password)
            } else {
                try await services.auth.signIn(email: email, password: password)
            }
        }
    }

    private func resetPassword() {
        guard !isWorking else { return }
        guard EmailCredentials.isValidEmail(email) else {
            errorMessage = AuthServiceError.emailInvalid.localizedDescription
            return
        }
        let email = email
        perform(successNotice: "If an account exists for that email, a reset link is on its way.") {
            try await services.auth.sendPasswordReset(email: email)
        }
    }

    private func perform(successNotice: String? = nil, _ operation: @escaping () async throws -> Void) {
        errorMessage = nil
        notice = nil
        isWorking = true
        Task {
            do {
                try await operation()
                notice = successNotice
            } catch {
                errorMessage = (error as? AuthServiceError)?.localizedDescription ?? error.localizedDescription
            }
            isWorking = false
        }
    }
}

/// Fourth sign-in option on `SignInView`, styled like the Google and wallet buttons.
struct EmailSignInButton: View {
    var isWorking: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.s) {
                Image(systemName: "envelope")
                    .foregroundStyle(Color.accentWarm)
                Text("Continue with email")
                    .font(.uiBody.weight(.medium))
                    .foregroundStyle(Color.textPrimary)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 50)
            .background(RoundedRectangle(cornerRadius: CornerRadius.medium).fill(Color.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium).strokeBorder(Color.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(isWorking)
        .opacity(isWorking ? 0.5 : 1)
        .accessibilityIdentifier("continue-with-email")
    }
}
