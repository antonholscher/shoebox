import BackupCore
import SwiftUI

/// Browses what is on the drive. Nothing here can change the drive.
struct MemoriesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var shown: Shown?
    @State private var path: [Route] = []
    @State private var opened: Opened?
    @State private var today = Calendar.current.startOfDay(for: Date())

    private struct Shown {
        var gallery: Gallery
        var memories: [Gallery.Memory]
        var isExactDay: Bool
    }

    private enum Route: Hashable { case year(Int), favorites }

    private struct Key: Hashable { var contents: Int; var isConnected: Bool; var today: Date }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if let drive = model.drive {
                        if let shown { overview(shown, drive) } else { ProgressView().frame(maxWidth: .infinity).padding(60) }
                    } else {
                        connect
                    }
                }
                .padding(.vertical)
            }
            .navigationTitle("Memories")
            .navigationDestination(for: Route.self) { route in
                if let drive = model.drive, let gallery = shown?.gallery {
                    switch route {
                    case .favorites:
                        GridPage(title: "Favourites", sections: gallery.favorites, showsYear: true, drive: drive, opened: $opened)
                    case .year(let year):
                        GridPage(title: yearName(year), sections: gallery.years.first { $0.year == year }?.months ?? [],
                                 showsYear: false, drive: drive, opened: $opened)
                    }
                }
            }
        }
        .fullScreenCover(item: $opened) { Viewer(opened: $0).environment(model) }
        .task(id: Key(contents: model.contents, isConnected: model.drive != nil, today: today)) { await load() }
        .onChange(of: model.drive == nil) { _, gone in if gone { shown = nil; path = []; opened = nil } }
        .onChange(of: phase) { _, phase in if phase == .active { today = Calendar.current.startOfDay(for: Date()) } }
    }

    private func load() async {
        guard let backup = model.drive?.backup else { return }
        let today = today
        let new = await Task.detached(priority: .userInitiated) {
            let gallery = Gallery(backup.records)
            let exact = gallery.memories(on: today, calendar: .current)
            let memories = exact.isEmpty ? gallery.memories(on: today, within: 3, calendar: .current) : exact
            return Shown(gallery: gallery, memories: memories, isExactDay: !exact.isEmpty)
        }.value
        if !Task.isCancelled { shown = new }
    }

    private var connect: some View {
        Card(icon: "photo.stack", title: "Your memories are on your drive") {
            Text("Plug in the drive to look through them, also those you have removed from this iPhone.")
            if model.activity == .opening { ProgressView() } else { BigButton("Choose Drive") { model.isPicking = true } }
        }
        .padding(.horizontal)
    }

    @ViewBuilder private func overview(_ shown: Shown, _ drive: ConnectedDrive) -> some View {
        if shown.gallery.count == 0 {
            Card(icon: "photo.stack", title: "No memories here yet") {
                Text("Photos appear here after the first backup.")
                BigButton("Go to Backup") { model.tab = .backup }
            }
            .padding(.horizontal)
        } else {
            if !shown.memories.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(shown.isExactDay ? "On This Day" : "Around This Day").font(.title2.bold()).padding(.horizontal)
                        .accessibilityIdentifier("thisDay")
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 12) {
                            ForEach(shown.memories) { memory in
                                if let first = memory.items.first(where: \.isFavorite) ?? memory.items.first {
                                    Button { opened = Opened(items: memory.items, start: first.id) } label: {
                                        Cover(item: first, drive: drive, title: memory.yearsAgo == 1 ? "1 year ago" : "\(memory.yearsAgo) years ago",
                                              count: memory.items.count)
                                            .frame(width: 240, height: 300)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                    .scrollIndicators(.hidden)
                    .frame(height: 300)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                if let first = shown.gallery.favorites.first?.items.last {
                    NavigationLink(value: Route.favorites) {
                        Cover(item: first, drive: drive, title: "Favourites", count: shown.gallery.favorites.reduce(0) { $0 + $1.items.count })
                            .frame(height: 150)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(shown.gallery.years) { year in
                    if let cover = year.cover {
                        NavigationLink(value: Route.year(year.year)) {
                            Cover(item: cover, drive: drive, title: yearName(year.year), count: year.count).frame(height: 150)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal)
        }
    }
}

struct Opened: Identifiable {
    var items: [GalleryItem]
    var start: String
    var id: String { start }
}

/// A picture with a title on it.
private struct Cover: View {
    let item: GalleryItem
    let drive: ConnectedDrive
    let title: String
    let count: Int

    var body: some View {
        Thumbnail(item: item, drive: drive)
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading) {
                    Text(title).font(.title3.bold())
                    Text(count == 1 ? "1 item" : "\(count) items").font(.footnote)
                }
                .foregroundStyle(.white)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
            }
            .clipShape(.rect(cornerRadius: 20))
            .contentShape(.rect(cornerRadius: 20))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), \(count == 1 ? "1 item" : "\(count) items")")
            .accessibilityAddTraits(.isButton)
    }
}

/// Fills whatever space it is given.
private struct Thumbnail: View {
    let item: GalleryItem
    let drive: ConnectedDrive
    @State private var image: UIImage?
    @State private var isMissing = false

    var body: some View {
        Rectangle().fill(.fill.tertiary)
            .overlay {
                if let image = image ?? DriveImages.shared.cached(item) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if isMissing {
                    Image(systemName: item.isVideo ? "video.slash" : "photo.badge.exclamationmark").foregroundStyle(.secondary)
                }
            }
            .clipped()
            .task(id: item.file.sha256) {
                image = nil
                isMissing = false
                let found = await DriveImages.shared.thumbnail(item, on: drive)
                guard !Task.isCancelled else { return }
                image = found
                isMissing = found == nil
            }
            // Only the cache decides how many pictures stay in memory.
            .onDisappear { image = nil }
    }
}

private struct GridPage: View {
    let title: String
    let sections: [Gallery.Section]
    let showsYear: Bool
    let drive: ConnectedDrive
    @Binding var opened: Opened?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 2)], spacing: 2, pinnedViews: .sectionHeaders) {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.items) { item in
                            Button { opened = Opened(items: section.items, start: item.id) } label: { cell(item) }
                                .buttonStyle(.plain)
                        }
                    } header: {
                        Text(name(section.month)).font(.headline)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.regularMaterial, in: .capsule)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func cell(_ item: GalleryItem) -> some View {
        Thumbnail(item: item, drive: drive)
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 4) {
                    if item.isFavorite { Image(systemName: "heart.fill") }
                    if item.isVideo { Image(systemName: "video.fill") }
                    if item.motion != nil { Image(systemName: "livephoto") }
                }
                .font(.caption).foregroundStyle(.white).shadow(radius: 2).padding(6)
            }
            .contentShape(.rect)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(describe(item))
            .accessibilityAddTraits(.isButton)
    }

    private func name(_ month: CaptureMonth) -> String {
        let parts = DateComponents(year: month.year, month: month.month, day: 1)
        guard !month.isUnknown, let date = Calendar(identifier: .gregorian).date(from: parts) else { return yearName(0) }
        return showsYear ? date.formatted(.dateTime.month(.wide).year()) : date.formatted(.dateTime.month(.wide))
    }
}

func describe(_ item: GalleryItem) -> String {
    (item.isVideo ? "Video" : "Photo") + (item.isFavorite ? ", favourite" : "")
        + (item.date.map { ", " + $0.formatted(date: .long, time: .shortened) } ?? "")
}
