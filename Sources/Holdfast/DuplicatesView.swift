import HoldfastCore
import SwiftUI

struct DuplicatesView: View {
    @Environment(Model.self) private var model
    @State private var confirming: [DuplicateGroup]?

    var body: some View {
        VStack(spacing: 0) {
            if model.job != nil, model.jobScreen == .duplicates {
                JobProgress().padding(20)
            } else if let groups = model.duplicates {
                let total = groups.reduce(0) { $0 + $1.reclaimable }
                Header(icon: "square.on.square", tint: .accentColor,
                       title: groups.isEmpty ? "No space to win back" : "\(size(total)) could be freed",
                       detail: result + (groups.isEmpty ? "No identical files in your places take up space twice."
                           : "These files are identical but stored more than once. They can share one set of data on the disk. Every file stays where it is, and editing one doesn’t change the others.")) {
                    if !groups.isEmpty {
                        Button("Share Storage…") { confirming = groups }.buttonStyle(.borderedProminent).disabled(model.job != nil)
                    }
                    Button("Look Again") { model.findDuplicates() }.disabled(model.job != nil)
                }
            } else {
                Header(icon: "square.on.square", tint: .accentColor, title: "Free space without deleting anything",
                       detail: "Identical files on the same drive can share one set of data. Holdfast looks through the places that support it (drives formatted as APFS).") {
                    Button("Look for Identical Files") { model.findDuplicates() }
                        .buttonStyle(.borderedProminent).disabled(model.job != nil || model.places.isEmpty)
                }
            }
            Divider()
            List(model.duplicates ?? []) { group in
                DisclosureGroup {
                    ForEach(group.files) { file in
                        HStack {
                            Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                            Spacer()
                            Button("Show in Finder", systemImage: "magnifyingglass.circle") { reveal(file.path) }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                } label: {
                    HStack {
                        Text((group.files[0].path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text("\(group.files.count.formatted()) files, \(size(group.size)) each").foregroundStyle(.secondary)
                        Spacer()
                        Text(size(group.reclaimable)).monospacedDigit()
                        Button("Share") { confirming = [group] }.disabled(model.job != nil)
                    }
                }
            }
        }
        .navigationTitle("Identical Files")
        .confirmationDialog("Share storage between identical files?", isPresented: .init(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { groups in
            Button("Share Storage") { model.share(groups) }
        } message: { _ in
            Text("Each file is compared byte by byte again first. Close apps that have these files open. Files that share storage also share damage, so this doesn’t replace a copy on another drive.")
        }
    }

    private var result: String {
        guard let result = model.shareResult else { return "" }
        return "Freed \(size(result.bytes)) from \(count(result.shared, "file"))" + (result.skipped.isEmpty ? ". " : "; \(count(result.skipped.count, "file")) skipped because they’re locked, executable, linked or changed in the last hour. ")
    }
}
