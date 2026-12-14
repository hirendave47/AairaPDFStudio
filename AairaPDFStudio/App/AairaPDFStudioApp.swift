import AppKit
import Darwin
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
                Button("Merge PDFs…") { state.mergeWithFiles() }
                    .disabled(state.documentURL == nil || state.isBusy)
                Divider()
                Button("Export corrected PDF…") { state.exportOutput() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!state.canExport)
                Button("Export validation report…") { state.exportReport() }
                    .disabled(state.executionResult == nil)
            }

            CommandMenu("Plan") {
                Button("Analyze Document") { state.startAnalyzeDocument() }
                    .disabled(state.documentInfo == nil || state.isBusy)

                Button("Generate Plan") { state.startGeneratePlan() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(state.documentInfo == nil || state.isBusy)

                Button("Apply Approved Changes") { state.requestApplyPlan() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(state.documentInfo == nil || state.isBusy)

                Button("Explain Plan") { state.startExplainPlan() }
                    .disabled(state.plan == nil || state.isExplaining)

                Divider()

                Button("Run OCR") { state.startOCR() }
                    .disabled(state.documentInfo == nil || state.isBusy)

                Button("Re-inspect Document") { state.startReinspect() }
                    .disabled((state.documentURL == nil && state.lastFailedURL == nil) || state.isBusy)

                Button("Cancel Current Work") { state.cancelCurrentWork() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(!state.isBusy && !state.isExplaining)

                Divider()

                Button("Undo Last Change") { state.startUndo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!state.canUndo)

                Button("Redo") { state.startRedo() }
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
            fflush(stdout)
            fflush(stderr)
            exit(code)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !HeadlessRunner.isHeadless
    }
}
