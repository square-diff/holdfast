import HoldfastCore
import SwiftUI

struct PlaceView: View {
    @Environment(Model.self) private var model
    let place: Place
    @State private var confirmsRemoval = false

    private var status: PlaceStatus { model.status[place.id] ?? PlaceStatus(online: true) }
    private var busy: Bool { model.job != nil || !status.online }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if model.job != nil, model.jobScreen == .place(place.id) {
                    JobProgress().padding(.horizontal, 20).padding(.bottom, 16)
                }
                Form {
                    Section {
                        LabeledContent("Files", value: "\(count(status.summary.files, "file")), \(size(status.summary.bytes))")
                        LabeledContent("Without a copy on another drive", value: status.summary.single == 0 ? "None" : "\(count(status.summary.single, "file")), \(size(status.summary.singleBytes))")
                        LabeledContent("Damaged", value: status.summary.damaged == 0 ? "None found" : status.summary.damaged.formatted())
                        LabeledContent("Last updated", value: ago(place.lastScanned))
                        LabeledContent("Last verified", value: ago(place.lastVerified))
                    }
                    Section {
                        Toggle(isOn: .init(get: { place.keepsRecoveryData }, set: { model.setKeepsRecoveryData(place, $0) })) {
                            Text("Keep recovery data")
                            Text("Lets Holdfast repair small damage even when there’s no second copy. Takes about 11% of the size of these files, more for very small ones, on this Mac. It isn’t a backup: it can’t replace a lost file or drive.")
                        }
                        .disabled(busy)
                        if place.keepsRecoveryData { LabeledContent("Recovery data for all places", value: size(model.recoveryBytes)) }
                    }
                    if !status.problems.isEmpty {
                        Section("Couldn’t be read (\(status.summary.problems.formatted()))") {
                            ForEach(status.problems.prefix(200)) { problem in
                                LabeledContent { Text(describe(problem.reason)) } label: {
                                    Text(problem.path).lineLimit(1).truncationMode(.middle).help(problem.path)
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
            }
        }
        .navigationTitle(place.name)
        .confirmationDialog("Remove “\(place.name)” from Holdfast?", isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) { model.remove(place) }
        } message: {
            Text("Your files stay where they are. Holdfast forgets what they contained, so it can no longer notice damage since today, and deletes their recovery data.")
        }
    }

    private var header: some View {
        Header(icon: place.path.hasPrefix("/Volumes/") ? "externaldrive" : "folder", tint: .accentColor, title: place.name,
               detail: status.online ? place.path : "Not connected. Holdfast remembers what’s on it.") {
            Button("Update") { model.scan([place], verify: false) }
                .disabled(busy).help("Reads new and edited files")
            Button("Verify") { model.scan([place], verify: true) }
                .disabled(busy).help("Reads every file again to look for damage")
            Menu("More") {
                Button("Show in Finder") { reveal(place.path) }.disabled(!status.online)
                Button("Export Checksum List…") { model.exportChecksums(place) }.disabled(model.job != nil)
                Divider()
                Button("Remove Place…", role: .destructive) { confirmsRemoval = true }.disabled(model.job != nil)
            }
            .fixedSize()
        }
    }
}
