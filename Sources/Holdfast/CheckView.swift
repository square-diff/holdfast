import HoldfastCore
import SwiftUI

struct CheckView: View {
    @Environment(Model.self) private var model
    @State private var targeted = false

    var body: some View {
        Group {
            if model.job != nil, model.jobScreen == .check {
                JobProgress().frame(maxWidth: 420).frame(maxWidth: .infinity, maxHeight: .infinity).padding()
            } else if let report = model.report {
                ReportView(report: report)
            } else {
                start
            }
        }
        .navigationTitle("Can I Delete This?")
        .dropDestination(for: URL.self) { urls, _ in
            guard model.job == nil, let url = urls.first, url.hasDirectoryPath else { return false }
            model.check(url)
            return true
        } isTargeted: { targeted = $0 }
    }

    private var start: some View {
        VStack(spacing: 14) {
            Image(systemName: "questionmark.folder").font(.system(size: 44)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text("Drop a folder or drive here").font(.title2.weight(.semibold))
            Text("Holdfast reads every file in it, then reads a copy of each one in your places. You find out what exists only here.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            Button("Choose a Folder…") { model.chooseFolderToCheck() }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.job != nil || model.places.isEmpty)
            if model.places.isEmpty {
                VStack(spacing: 8) {
                    Text("First, add the places where copies might be: a backup drive, or your Documents folder.")
                        .multilineTextAlignment(.center).frame(maxWidth: 380)
                    Button("Add a Place…") { model.choosePlaces() }.disabled(model.job != nil)
                }
                .padding(.top, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(targeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), style: .init(lineWidth: 2, dash: [8, 6]))
        }
        .padding(20)
    }
}

private struct ReportView: View {
    @Environment(Model.self) private var model
    let report: CheckReport
    @State private var filter: Filter?

    enum Filter: String, CaseIterable, Identifiable {
        case onlyHere = "Only Here", unchecked = "Not Checked", needsDrive = "Drive Needed", sameDrive = "Same Drive", separate = "On Another Drive"
        var id: Self { self }
    }

    private struct Line: Identifiable {
        var path: String
        var size: Int64?
        var detail: String
        var copy: String?
        var id: String { path }
    }

    /// Grouped once per report; a drive can hold a million files.
    private struct Lines {
        var all: [Filter: [Line]] = [:]

        init(_ report: CheckReport) {
            all[.unchecked] = report.problems.map { Line(path: $0.path, detail: describe($0.reason)) }
            for file in report.files {
                let (filter, detail, copy): (Filter, String, String?) = switch file.status {
                case .onlyHere: (.onlyHere, "No other copy found", nil)
                case .needsDrive(let place, let date): (.needsDrive, "On “\(place)”, last read \(ago(date))", nil)
                case .sameDrive(let place, let path): (.sameDrive, "Copy in “\(place)”", path)
                case .separateDrive(let place, let path): (.separate, "Copy in “\(place)”", path)
                }
                all[filter, default: []].append(Line(path: file.path, size: file.size, detail: detail, copy: copy))
            }
            for filter in all.keys { all[filter]?.sort { $0.path < $1.path } }
        }
    }

    @State private var lines: Lines?

    private func total(_ filter: Filter) -> Int { lines?.all[filter]?.count ?? 0 }
    private func bytes(_ filter: Filter) -> Int64 { lines?.all[filter]?.reduce(0) { $0 + ($1.size ?? 0) } ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            if lines != nil { header }
            if let rescued = model.rescued {
                Text("\(count(rescued.copied, "file")) copied and read back." + (rescued.failed.isEmpty ? "" : " \(count(rescued.failed.count, "file")) couldn’t be copied.")
                    + (rescued.programs == 0 ? "" : " \(count(rescued.programs, "copy is a program", "copies are programs")). " + programNote))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 80).padding(.bottom, 14)
            }
            Divider()
            if report.files.isEmpty && report.problems.isEmpty {
                Spacer()
            } else {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases.filter { total($0) > 0 }) { Text("\($0.rawValue) (\(total($0).formatted()))").tag(Optional($0)) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(10)
                table
            }
            Divider()
            Text(footnote).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .onAppear(perform: group)
        .onChange(of: report.finished) { group() }
        .onChange(of: model.rescued?.folder) { group() }
    }

    private func group() {
        let lines = Lines(report)
        self.lines = lines
        filter = Filter.allCases.first { lines.all[$0]?.isEmpty == false }
    }

    private var footnote: String {
        var parts = ["Compares file contents, not Finder tags or comments."]
        if report.links > 0 { parts.append("\(count(report.links, "link")) not followed.") }
        if report.emptyFiles > 0 { parts.append("\(count(report.emptyFiles, "empty file")) ignored.") }
        return parts.joined(separator: " ")
    }

    private var table: some View {
        Table(filter.flatMap { lines?.all[$0] } ?? []) {
            TableColumn("File") { line in Text(line.path).lineLimit(1).truncationMode(.middle).help(line.path) }
            TableColumn("Size") { line in Text(line.size.map(size) ?? "").monospacedDigit() }.width(80)
            TableColumn("Copy") { line in Text(line.detail).lineLimit(1).foregroundStyle(.secondary).help(line.copy ?? line.detail) }
        }
        .contextMenu(forSelectionType: Line.ID.self) { ids in
            if let id = ids.first, let line = filter.flatMap({ lines?.all[$0] })?.first(where: { $0.id == id }) {
                Button("Show in Finder") { reveal(report.folder + "/" + line.path) }
                if let copy = line.copy { Button("Show the Copy in Finder") { reveal(copy) } }
            }
        }
    }

    @ViewBuilder private var header: some View {
        let time = report.finished.formatted(date: .omitted, time: .shortened)
        switch report.verdict {
        case .safe:
            Header(icon: "checkmark.circle.fill", tint: .green, title: "Yes. Every file in “\(report.name)” has a copy on another drive.",
                   detail: "Holdfast read all \(count(report.files.count, "file")) and a copy of each, finishing at \(time). Files added or changed after that aren’t covered.") { common }
        case .onlyHere:
            Header(icon: "xmark.octagon.fill", tint: .red, title: "No. \(count(total(.onlyHere), "file")) \(total(.onlyHere) == 1 ? "exists" : "exist") only in “\(report.name)”.",
                   detail: "Your places hold no good copy of them. That’s \(size(bytes(.onlyHere))) you could lose. Copy them somewhere else first, or look through them below.") {
                copyMenu("Copy Them To", model.destinations) { $0 == .onlyHere }
                common
            }
        case .unreadable:
            Header(icon: "exclamationmark.triangle.fill", tint: .orange, title: "Can’t say. \(count(total(.unchecked), "item")) couldn’t be checked.",
                   detail: "Nothing that could be read exists only here, but these need a look before you delete “\(report.name)”.") { common }
        case .needsDrive:
            Header(icon: "externaldrive.badge.questionmark", tint: .orange, title: "Not yet. The copies of \(count(total(.needsDrive), "file")) are on drives that aren’t connected.",
                   detail: "Connect the drives listed below and check again, so those copies can be read.") { common }
        case .sameDrive:
            Header(icon: "exclamationmark.triangle.fill", tint: .orange, title: "Only if this drive keeps working.",
                   detail: "Every file has a copy, but \(count(total(.sameDrive), "copy", "copies")) \(total(.sameDrive) == 1 ? "is" : "are") on the same drive as “\(report.name)”, or on a disk image or drive that Holdfast can’t tell apart from it.") {
                copyMenu("Copy Them To", model.destinations.filter(\.separate)) { if case .sameDrive = $0 { true } else { false } }
                common
            }
        case .nothingToCheck:
            Header(icon: "folder", tint: .secondary, title: "There’s nothing to lose in “\(report.name)”.",
                   detail: "It holds no files with anything in them.") { common }
        }
    }

    @ViewBuilder private var common: some View {
        if let rescued = model.rescued {
            Button("Show Copied Files") { reveal(rescued.folder) }
        }
        Button("Check Again") { model.check(URL(fileURLWithPath: report.folder)) }.disabled(model.job != nil)
        Button("Done") { model.report = nil; model.rescued = nil }
    }

    private func copyMenu(_ title: String, _ destinations: [Destination], _ wanted: @escaping @Sendable (CopyStatus) -> Bool) -> some View {
        Menu(title) {
            ForEach(destinations) { destination in
                Button(destination.separate ? destination.place.name : "\(destination.place.name) (same drive)") {
                    model.rescue(to: destination.place, including: wanted)
                }
            }
            if destinations.isEmpty { Text("Add a place on another drive first") }
        }
        .fixedSize()
        .disabled(model.job != nil)
    }
}
