import AppKit
import HoldfastCore
import Observation

enum Screen: Hashable {
    case check, damage, duplicates, place(Int64)
}

/// Opens saved folders. macOS only lets the app into folders the person picked, and only through these bookmarks.
final class Bookmarks: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [Int64: URL] = [:]
    private var renewed: [Int64: Data] = [:]

    static func make(for url: URL) throws -> Data {
        try url.bookmarkData(options: .withSecurityScope)
    }

    func locate(_ place: Place) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let url = open[place.id] {
            if access(url.path, R_OK) == 0 { return url.path }
            url.stopAccessingSecurityScopedResource()
            open[place.id] = nil
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: place.bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource() else { return nil }
        guard access(url.path, R_OK) == 0 else {
            url.stopAccessingSecurityScopedResource()
            return nil
        }
        open[place.id] = url
        if stale { renewed[place.id] = try? Self.make(for: url) }
        return url.path
    }

    func takeRenewed() -> [Int64: Data] {
        lock.lock(); defer { lock.unlock() }
        defer { renewed = [:] }
        return renewed
    }

    func forget(_ id: Int64) {
        lock.lock(); defer { lock.unlock() }
        open.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    }
}

struct PlaceStatus: Sendable {
    var summary = PlaceSummary()
    var online = false
    var problems: [ProblemFile] = []
}

struct Destination: Identifiable, Sendable {
    var place: Place
    var separate: Bool
    var id: Int64 { place.id }
}

@MainActor @Observable
final class Model {
    var screen: Screen? = .check
    var places: [Place] = []
    var status: [Int64: PlaceStatus] = [:]
    var damaged: [DamagedFile] = []
    var duplicates: [DuplicateGroup]?
    var shareResult: ShareResult?
    var report: CheckReport?
    var destinations: [Destination] = []
    var rescued: RescueResult?
    var recoveryBytes: Int64 = 0
    var message: String?

    /// The one operation in progress.
    private(set) var job: Job?
    private(set) var jobScreen: Screen?

    let engine: Engine
    @ObservationIgnored private let bookmarks: Bookmarks
    @ObservationIgnored private var refreshing: Task<Void, Never>?

    init(storage: URL) throws {
        let bookmarks = Bookmarks()
        self.bookmarks = bookmarks
        engine = try Engine(storage: storage) { bookmarks.locate($0) }
    }

    /// For previews and screenshots.
    init(engine: Engine) {
        bookmarks = Bookmarks()
        self.engine = engine
    }

    // MARK: Work

    /// Runs one long operation off the main thread, then refreshes what is shown.
    func perform<T: Sendable>(on screen: Screen, _ work: @escaping @Sendable (Engine, Job) throws -> T,
                              then finish: @escaping @MainActor (T) -> Void = { _ in }) {
        guard job == nil else { return }
        let job = Job(), engine = engine
        self.job = job
        jobScreen = screen
        // Reading whole drives takes a while; do not let the Mac sleep halfway.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Reading files")
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try work(engine, job) } }.value
            ProcessInfo.processInfo.endActivity(activity)
            self.job = nil
            jobScreen = nil
            switch result {
            case .success(let value): finish(value)
            case .failure(HoldfastError.cancelled): break
            case .failure(let error): message = describe(error)
            }
            refresh()
        }
    }

    func refresh() {
        refreshing?.cancel()
        let engine = engine, bookmarks = bookmarks
        refreshing = Task {
            let loaded = await Task.detached { () -> Result<([Place], [Int64: PlaceStatus], [DamagedFile], Int64), Error> in
                Result {
                    let places = try engine.places()
                    var status: [Int64: PlaceStatus] = [:]
                    for place in places {
                        status[place.id] = PlaceStatus(summary: try engine.summary(of: place), online: engine.isOnline(place),
                                                       problems: try engine.problems(in: place))
                    }
                    let renewed = bookmarks.takeRenewed()
                    for place in places { if let data = renewed[place.id] { try engine.updateBookmark(place, data) } }
                    return (places, status, try engine.damagedFiles(), engine.recoveryDataSize())
                }
            }.value
            guard !Task.isCancelled else { return }
            switch loaded {
            case .success(let new):
                (places, status, damaged, recoveryBytes) = new
                if case .place(let id) = screen, !places.contains(where: { $0.id == id }) { screen = .check }
            case .failure(let error): message = describe(error)
            }
        }
    }

    // MARK: Places

    func choosePlaces() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders or drives where copies of your files are kept."
        guard panel.runModal() == .OK else { return }
        addPlaces(panel.urls)
    }

    func addPlaces(_ urls: [URL]) {
        do {
            var added: [Place] = []
            for url in urls {
                added.append(try engine.addPlace(path: url.path, bookmark: try Bookmarks.make(for: url)))
            }
            guard let first = added.first else { return }
            places = try engine.places()
            screen = .place(first.id)
            scan(added, verify: false)
        } catch {
            message = describe(error)
            refresh()
        }
    }

    func scan(_ places: [Place], verify: Bool) {
        guard let first = places.first else { return }
        perform(on: places.count == 1 ? .place(first.id) : screen ?? .check) { engine, job in
            for place in places where engine.isOnline(place) { try engine.scan(place, verify: verify, job) }
        }
    }

    func remove(_ place: Place) {
        perform(on: .place(place.id)) { engine, _ in try engine.removePlace(place) } then: { [bookmarks] in
            bookmarks.forget(place.id)
        }
    }

    func setKeepsRecoveryData(_ place: Place, _ on: Bool) {
        perform(on: .place(place.id)) { engine, job in
            try engine.setKeepsRecoveryData(place, on)
            if on { try engine.scan(place, verify: false, job) }
        }
    }

    func exportChecksums(_ place: Place) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(place.name) SHA256SUMS.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform(on: .place(place.id)) { engine, _ in
            try Data(engine.checksumList(for: place).utf8).write(to: url)
        }
    }

    // MARK: Checking a folder

    func chooseFolderToCheck() {
        guard job == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Check"
        panel.message = "Choose the folder or drive you’re thinking of deleting."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        check(url)
    }

    func check(_ url: URL, keepingRescue: Bool = false) {
        guard job == nil else { return }
        screen = .check
        guard (try? engine.places().isEmpty) == false else {
            message = "Add a place first. Without one, there’s nothing to compare “\(url.lastPathComponent)” with."
            return
        }
        report = nil
        if !keepingRescue { rescued = nil }
        // Dropped folders need this; for chosen ones it does nothing. Kept open so the report's files stay reachable.
        _ = url.startAccessingSecurityScopedResource()
        let path = url.path
        perform(on: .check) { engine, job in
            let report = try engine.check(folder: path, job)
            return (report, try engine.destinations(for: report).map { Destination(place: $0.place, separate: $0.separate) })
        } then: { [self] in (report, destinations) = $0 }
    }

    func rescue(to place: Place, including wanted: @escaping @Sendable (CopyStatus) -> Bool) {
        guard let report else { return }
        perform(on: .check) { engine, job in try engine.rescue(report, including: wanted, to: place, job) } then: { [self] in
            rescued = $0
            // Only reading everything again can say whether the folder is safe to delete now.
            check(URL(fileURLWithPath: report.folder), keepingRescue: true)
        }
    }

    // MARK: Damage and duplicates

    func repair(_ files: [DamagedFile]) {
        perform(on: .damage) { engine, job in
            var failed: [String] = [], programs = false
            for file in files {
                do {
                    let aside = try engine.repair(file, job)
                    programs = programs || isProgram(aside)
                } catch HoldfastError.cancelled { throw HoldfastError.cancelled } catch {
                    failed.append("\(file.path): \(describe(error))")
                }
            }
            var notes = Array(failed.prefix(5))
            if programs { notes.append("Some repaired files are programs or scripts. " + programNote) }
            return notes
        } then: { [self] notes in
            if !notes.isEmpty { message = notes.joined(separator: "\n\n") }
        }
    }

    func acceptAsIs(_ file: DamagedFile) {
        perform(on: .damage) { engine, job in try engine.acceptAsIs(file, job) }
    }

    func findDuplicates() {
        shareResult = nil
        perform(on: .duplicates) { engine, job in try engine.duplicates(job) } then: { [self] in duplicates = $0 }
    }

    func share(_ groups: [DuplicateGroup]) {
        perform(on: .duplicates) { engine, job in
            (try engine.share(groups, job), try engine.duplicates(job))
        } then: { [self] in (shareResult, duplicates) = $0 }
    }
}

func reveal(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
}

// MARK: Words

/// macOS marks every file a sandboxed app writes, and can refuse to run programs that carry the mark.
let programNote = "If macOS refuses to run one, remove the quarantine mark it puts on files written by sandboxed apps. In Terminal: xattr -d com.apple.quarantine, then the file."

func describe(_ error: Error) -> String {
    switch error {
    case HoldfastError.placeOffline:
        "That place isn’t connected. Connect the drive and try again. Nothing in the catalog was changed."
    case HoldfastError.overlapsPlace(let name):
        "This folder overlaps “\(name)”, which is already a place. Counting the same files twice would make them look like copies."
    case HoldfastError.notEnoughSpace(let needed):
        "There isn’t enough free space. This needs \(size(needed))."
    case HoldfastError.noGoodCopy:
        "There’s no undamaged copy to repair from, and no recovery data that can rebuild it. The file was left as it is."
    case HoldfastError.editedSince: "It was edited after the damage was found, so it was left alone. Update the place to look at it again."
    case HoldfastError.cannotShare(let reason): reason
    case HoldfastError.catalog(let reason): "Holdfast’s catalog reported a problem: \(reason)"
    case HoldfastError.problem(let problem): describe(problem)
    case HoldfastError.io(ENOSPC): "The disk is full."
    case HoldfastError.io(let code): String(cString: strerror(code)) + "."
    default: error.localizedDescription
    }
}

func describe(_ problem: FileProblem) -> String {
    switch problem {
    case .cloudOnly: "Stored in the cloud, not on this Mac"
    case .noPermission: "No permission to read it"
    case .unreadable: "The disk couldn’t read it"
    case .changedWhileReading: "Changed while it was being read"
    case .resourceFork: "Has a resource fork, which isn’t compared"
    case .otherDisk: "Another disk is mounted here"
    case .badName: "Its name isn’t valid text"
    }
}

func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

func count(_ n: Int, _ noun: String, _ plural: String? = nil) -> String { "\(n.formatted()) \(n == 1 ? noun : plural ?? noun + "s")" }

func ago(_ date: Date?) -> String {
    date.map { $0.timeIntervalSinceNow > -60 ? "just now" : $0.formatted(.relative(presentation: .named)) } ?? "never"
}
