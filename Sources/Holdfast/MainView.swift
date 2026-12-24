import HoldfastCore
import SwiftUI

struct MainView: View {
    @Environment(Model.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 210, ideal: 240)
        } detail: {
            Group {
                switch model.screen ?? .check {
                case .check: CheckView()
                case .damage: DamageView()
                case .duplicates: DuplicatesView()
                case .place(let id):
                    if let place = model.places.first(where: { $0.id == id }) { PlaceView(place: place) }
                }
            }
            .frame(minWidth: 520, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        }
        .alert("Something needs your attention", isPresented: .init(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.message ?? "")
        }
        .task { model.refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in model.refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in model.refresh() }
    }
}

struct Sidebar: View {
    @Environment(Model.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.screen) {
            Label("Can I Delete This?", systemImage: "questionmark.folder").tag(Screen.check)
            Label("Damaged Files", systemImage: "bandage").tag(Screen.damage).badge(model.damaged.count)
            Label("Identical Files", systemImage: "square.on.square").tag(Screen.duplicates)
            Section("Places") {
                ForEach(model.places) { place in
                    PlaceRow(place: place, status: model.status[place.id]).tag(Screen.place(place.id))
                }
                Button("Add a Place…", systemImage: "plus") { model.choosePlaces() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(model.job != nil)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.job != nil, model.jobScreen != model.screen {
                JobProgress().padding(12)
            }
        }
    }
}

private struct PlaceRow: View {
    let place: Place
    let status: PlaceStatus?

    private var detail: String {
        guard let status else { return "" }
        if !status.online { return "Not connected" }
        if place.lastScanned == nil { return "Not read yet" }
        return status.summary.single == 0 ? "All on another drive too" : "\(count(status.summary.single, "file")) on no other drive"
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(place.name).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: place.path.hasPrefix("/Volumes/") ? "externaldrive" : "folder")
        }
        .opacity(status?.online == false ? 0.6 : 1)
        .accessibilityElement(children: .combine)
    }
}

/// What the current operation is doing, with a way to stop it.
struct JobProgress: View {
    @Environment(Model.self) private var model

    var body: some View {
        if let job = model.job {
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                let state = job.snapshot
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(state.step.isEmpty ? "Working" : state.step).fontWeight(.medium)
                        Spacer()
                        Button("Stop") { job.cancel() }
                            .controlSize(.small)
                            .disabled(job.isCancelled)
                    }
                    ProgressView().progressViewStyle(.linear)
                    Text("\(count(state.files, "file")), \(size(state.bytes)) read")
                        .monospacedDigit()
                    Text(state.current.isEmpty ? " " : state.current)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            .accessibilityElement(children: .contain)
        }
    }
}

/// Headline, explanation and actions at the top of a screen.
struct Header<Actions: View>: View {
    var icon: String
    var tint: Color
    var title: String
    var detail: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 34))
                .foregroundStyle(tint)
                .frame(width: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(detail).foregroundStyle(.secondary)
                HStack { actions }.padding(.top, 6)
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(20)
    }
}
