import AppKit
import SwiftUI
import Testing
@testable import Holdfast
@testable import HoldfastCore

/// Draws the main screens off-screen: HOLDFAST_SCREENSHOTS=/some/folder swift test --filter Screenshot
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["HOLDFAST_SCREENSHOTS"] != nil), .serialized)
struct ScreenshotTests {
    private func draw(_ name: String, _ model: Model, dark: Bool = false) async throws {
        try await draw(name, MainView().environment(model), width: 980, dark: dark)
    }

    private func draw(_ name: String, _ content: some View, width: CGFloat, dark: Bool = false) async throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 640), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: content.frame(width: width, height: 640).background(Color(nsColor: .windowBackgroundColor)))
        for _ in 0..<12 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        let view = try #require(window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let folder = ProcessInfo.processInfo.environment["HOLDFAST_SCREENSHOTS"]!
        try #require(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder + "/\(name).png"))
        window.contentView = nil
    }

    private func finish(_ model: Model) async throws {
        while model.job != nil { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
    }

    @Test func screens() async throws {
        let f = try Fixture()
        try await draw("1-start-empty", Model(engine: f.engine))

        for i in 1...40 {
            let photo = randomData(200_000 + i * 9_000)
            try f.write("DriveA/Old Laptop/Photos/2019/IMG_\(4000 + i).jpg", photo)
            if i > 6 { try f.write("DriveB/Backup/Photos/2019/IMG_\(4000 + i).jpg", photo) }
            if i % 4 == 0 {
                try f.write("DriveA/Documents/Trips/Lisbon/IMG_\(4000 + i).jpg", photo)
                try f.write("DriveA/Documents/To sort/IMG_\(4000 + i) copy.jpg", photo)
            }
        }
        try f.write("DriveA/Documents/Taxes/2024 return.pdf", randomData(300_000))
        try f.write("DriveB/Backup/Taxes/2024 return.pdf", try f.read("DriveA/Documents/Taxes/2024 return.pdf"))
        try f.write("DriveA/Documents/Letters/Lease.pdf", randomData(150_000))
        let documents = try f.add("DriveA/Documents")
        let backup = try f.add("DriveB/Backup")
        let model = Model(engine: f.engine)
        model.refresh()
        try await finish(model)
        try await draw("2-start", model)

        model.check(URL(fileURLWithPath: f.path("DriveA/Old Laptop")))
        try await finish(model)
        try await draw("3-only-here", model)
        try await draw("3-only-here-dark", model, dark: true)
        model.rescue(to: backup, including: { $0 == .onlyHere })
        try await finish(model)
        try await draw("4-same-drive", model)
        model.rescue(to: backup, including: { if case .sameDrive = $0 { true } else { false } })
        try await finish(model)
        #expect(model.report?.verdict == .safe)
        try await draw("4-safe", model)

        model.screen = .duplicates
        model.findDuplicates()
        try await finish(model)
        try await draw("5-identical", model)

        try f.damage("DriveA/Documents/Taxes/2024 return.pdf", at: 900, count: 40)
        try f.damage("DriveA/Documents/Letters/Lease.pdf", at: 900, count: 40)
        chmod(f.path("DriveA/Documents/To sort"), 0)
        model.scan([documents], verify: true)
        try await finish(model)
        chmod(f.path("DriveA/Documents/To sort"), 0o755)
        model.screen = .damage
        try await draw("6-damage", model)
        model.screen = .place(documents.id)
        try await draw("7-place", model)
        // The split view's own sidebar does not draw off-screen, so draw it on its own.
        try await draw("8-sidebar", Sidebar().listStyle(.inset).environment(model), width: 260)
        #expect(model.message == nil)
    }
}
