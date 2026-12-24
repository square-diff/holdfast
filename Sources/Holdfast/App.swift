import HoldfastCore
import SwiftUI

@main
struct HoldfastApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model: Model?
    @State private var failure: String?

    init() {
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let model = try Model(storage: support.appendingPathComponent("Holdfast", isDirectory: true))
            _model = State(initialValue: model)
            AppDelegate.model = model
        } catch {
            _failure = State(initialValue: describe(error))
        }
    }

    var body: some Scene {
        Window("Holdfast", id: "main") {
            if let model {
                MainView().environment(model)
            } else {
                ContentUnavailableView("Holdfast can’t open its catalog", systemImage: "externaldrive.badge.xmark",
                                       description: Text((failure ?? "") + "\nYour own files aren’t affected."))
            }
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Check a Folder…") { model?.chooseFolderToCheck() }
                    .keyboardShortcut("o").disabled(model?.job != nil)
                Button("Add a Place…") { model?.choosePlaces() }
                    .keyboardShortcut("n").disabled(model?.job != nil)
                Divider()
                Button("Update All Places") { model.map { $0.scan($0.places, verify: false) } }
                    .keyboardShortcut("r").disabled(model?.job != nil || model?.places.isEmpty != false)
                Button("Verify All Places") { model.map { $0.scan($0.places, verify: true) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(model?.job != nil || model?.places.isEmpty != false)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: Model?

    /// A folder dropped on the Dock icon, or opened with Holdfast from Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first(where: \.hasDirectoryPath) { Self.model?.check(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Lets the operation in progress stop at a safe point first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let job = Self.model?.job else { return .terminateNow }
        job.cancel()
        Task {
            while Self.model?.job != nil { try? await Task.sleep(for: .milliseconds(50)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
