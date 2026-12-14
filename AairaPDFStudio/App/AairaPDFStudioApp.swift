import AppKit
import SwiftUI

@main
struct AairaPDFStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("Aaira PDF Studio") {
            if HeadlessRunner.isHeadless {
                EmptyView()
            } else {
                MainWindowView()
                    .environmentObject(state)
            }
        }
        .defaultSize(width: 1380, height: 860)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open PDF…") { state.presentOpenPanel() }
                    .keyboardShortcut("o", modifiers: .command)
                Divider()
                Button("Export corrected PDF…") { state.exportOutput() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(state.executionResult == nil)
                Button("Export validation report…") { state.exportReport() }
                    .disabled(state.executionResult == nil)
            }

            CommandMenu("Plan") {
                Button("Generate Plan") {
                    Task { await state.generatePlan() }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(state.documentInfo == nil)

                Button("Apply Approved Changes") {
                    Task { await state.applyPlan() }
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(state.documentInfo == nil)

                Button("Explain Plan") {
                    Task { await state.explainPlan() }
                }
                .disabled(state.plan == nil)

                Divider()

                Button("Run OCR") {
                    Task { await state.runOCR() }
                }
                .disabled(state.documentInfo == nil)

                Button("Cancel Current Work") { state.cancelCurrentWork() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(!(state.isPlanning || state.isExecuting || state.isRunningOCR))

                Divider()

                Button("Undo Last Change") {
                    Task { await state.undoLastChange() }
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!state.canUndo)

                Button("Redo") {
                    Task { await state.redoLastChange() }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!state.canRedo)
            }

            CommandGroup(after: .sidebar) {
                Button("Compare Original and Modified") {
                    state.comparisonMode.toggle()
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(state.modifiedDocument == nil)
                Button("Processing Log") { state.showLogs = true }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
            }

            CommandGroup(replacing: .help) {
                Button("Aaira PDF Studio Help") {
                    state.toastMessage = "Describe a change, generate a plan, review, then apply."
                }
            }
        }

        Settings {
            SettingsView()
                .environmentObject(state)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard HeadlessRunner.isHeadless else { return }
        NSApp.setActivationPolicy(.accessory)
        NSApp.windows.forEach { $0.orderOut(nil) }
        Task { @MainActor in
            let code = await HeadlessRunner.run()
            NSApp.terminate(nil)
            exit(code)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !HeadlessRunner.isHeadless
    }
}
