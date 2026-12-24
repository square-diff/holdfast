import HoldfastCore
import SwiftUI

struct DamageView: View {
    @Environment(Model.self) private var model

    private var repairable: [DamagedFile] { model.damaged.filter(\.canRepair) }
    private var oldest: Place? { model.places.min { ($0.lastVerified ?? .distantPast) < ($1.lastVerified ?? .distantPast) } }

    var body: some View {
        VStack(spacing: 0) {
            if model.job != nil, model.jobScreen == .damage {
                JobProgress().padding(20)
            } else if model.damaged.isEmpty {
                Header(icon: "checkmark.shield", tint: oldest?.lastVerified == nil ? .secondary : .green,
                       title: oldest?.lastVerified == nil ? "Not everything has been verified yet" : "No damage found",
                       detail: empty) {
                    Button("Verify All Places") { model.scan(model.places, verify: true) }.disabled(model.job != nil || model.places.isEmpty)
                }
            } else {
                Header(icon: "bandage.fill", tint: .red, title: "\(count(model.damaged.count, "file")) damaged",
                       detail: "The contents are different but the modification date isn’t, or the disk can no longer read them. That usually means a failing disk. Repairing keeps the damaged version next to the repaired one.") {
                    Button("Repair \(repairable.count == model.damaged.count ? "All" : count(repairable.count, "File"))") { model.repair(repairable) }
                        .buttonStyle(.borderedProminent).disabled(model.job != nil || repairable.isEmpty)
                }
            }
            Divider()
            List(model.damaged) { file in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                        Text("\(file.place.name), \(size(file.size)), last good \(ago(file.lastGood))").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if file.canRepair {
                        Button("Repair") { model.repair([file]) }
                    } else {
                        Text("No good copy found").foregroundStyle(.secondary)
                    }
                    Menu("More", systemImage: "ellipsis.circle") {
                        Button("Show in Finder") { reveal(file.place.path + "/" + file.path) }
                        Button("This Change Was Intended") { model.acceptAsIs(file) }
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                }
                .disabled(model.job != nil)
            }
        }
        .navigationTitle("Damaged Files")
    }

    private var empty: String {
        guard let oldest else { return "Add a place first. Then Verify reads its files and notices any whose contents changed on their own." }
        return oldest.lastVerified == nil
            ? "Verify reads every file again and notices any whose contents changed on their own. “\(oldest.name)” has never been verified."
            : "Every place has been read in full. The longest ago was “\(oldest.name)”, \(ago(oldest.lastVerified)). Once a month is a good habit."
    }
}
