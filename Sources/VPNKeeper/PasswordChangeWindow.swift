import AppKit
import SwiftUI
import VPNCore

/// Окно нового пароля. Живёт, пока Cisco ждёт ответа; пароль уходит только в диалог Cisco.
@MainActor
final class PasswordChangeWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var continuation: CheckedContinuation<PasswordChangeReply, Never>?

    var isOpen: Bool { continuation != nil }

    func ask(_ prompt: PasswordChangePrompt, currentPassword: String) async -> PasswordChangeReply {
        close()
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let view = PasswordChangeView(prompt: prompt, currentPassword: currentPassword) { [weak self] reply in
                self?.finish(reply)
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Новый пароль VPN"
            window.styleMask = [.titled, .closable]
            window.level = .floating
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Вход завершился без ответа пользователя (таймаут, сон, отключение).
    func close() { finish(.cancel) }

    func windowWillClose(_ notification: Notification) { finish(.cancel) }

    private func finish(_ reply: PasswordChangeReply) {
        let pending = continuation
        continuation = nil
        let closing = window
        window = nil
        closing?.delegate = nil
        closing?.close()
        pending?.resume(returning: reply)
    }
}

private struct PasswordChangeView: View {
    let prompt: PasswordChangePrompt
    let currentPassword: String
    let reply: (PasswordChangeReply) -> Void
    @State private var password = ""
    @State private var confirmation = ""
    @State private var problem: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(prompt.optional ? "Срок действия пароля скоро истечёт" : "Сервер требует новый пароль")
                .font(.headline)
            if let notice = prompt.notice {
                Text("Ответ сервера: " + notice).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Новый пароль")
                SecureField("", text: $password).focused($focused).accessibilityLabel("Новый пароль")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Повторите новый пароль")
                SecureField("", text: $confirmation).accessibilityLabel("Повторите новый пароль")
            }
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Text(
                "Это пароль вашей учётной записи: он сменится не только для VPN. VPN Keeper сохранит его в Связке ключей, когда сервер подтвердит смену. На ввод есть 5 минут."
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Отмена", role: .cancel) { reply(.cancel) }.keyboardShortcut(.cancelAction)
                Spacer()
                if prompt.optional { Button("Сменить позже") { reply(.keepCurrent) } }
                Button("Сменить пароль", action: submit).keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 420)
        .onAppear {
            _ = PasswordKeyboard.selectEnglish()
            focused = true
        }
    }

    private func submit() {
        problem = PasswordChangeRules.problem(password, confirmation: confirmation, current: currentPassword)
        if problem == nil { reply(.submit(password)) }
    }
}
