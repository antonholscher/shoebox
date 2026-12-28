import AVKit
import BackupCore
import SwiftUI

/// One photo or video at a time, full screen, straight from the drive.
struct Viewer: View {
    let opened: Opened
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var current: String?
    @State private var player: AVPlayer?

    init(opened: Opened) {
        self.opened = opened
        _current = State(initialValue: opened.start)
    }

    private var item: GalleryItem? { opened.items.first { $0.id == current } }

    /// The shown page and its neighbours. Only these hold a full-size picture.
    private var nearby: Set<String> {
        guard let index = opened.items.firstIndex(where: { $0.id == current }) else { return [opened.start] }
        return Set(opened.items[max(0, index - 1)...min(opened.items.count - 1, index + 1)].map(\.id))
    }

    var body: some View {
        NavigationStack {
            // The full screen, so that a page is exactly as wide as one swipe.
            GeometryReader { screen in
                if let drive = model.drive {
                    let near = nearby
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 0) {
                            ForEach(opened.items) { item in
                                Page(item: item, drive: drive, isNear: near.contains(item.id), player: item.id == current ? player : nil) {
                                    play(item, on: drive)
                                }
                                .frame(width: screen.size.width, height: screen.size.height)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: $current)
                    .scrollIndicators(.hidden)
                }
            }
            .ignoresSafeArea()
            .background(.black)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(item?.date?.formatted(date: .long, time: .omitted) ?? "Unknown date").font(.subheadline.bold())
                        if let date = item?.date { Text(date.formatted(date: .omitted, time: .shortened)).font(.caption) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) { if let item { actions(item) } }
        }
        .preferredColorScheme(.dark)
        .onAppear { model.forgetSaves() }
        .onChange(of: current) { stop() }
        .onDisappear { stop() }
    }

    private func actions(_ item: GalleryItem) -> some View {
        VStack(spacing: 10) {
            switch model.saves[item.id] {
            case .saving: Label { Text("Saving…") } icon: { ProgressView() }
            case .saved: Label("Saved to iPhone", systemImage: "checkmark.circle.fill")
            case .alreadyThere: Label("Already on this iPhone", systemImage: "iphone.gen3")
            case .failed(let reason): Text(reason).multilineTextAlignment(.center)
            case nil: EmptyView()
            }
            HStack(spacing: 12) {
                if let motion = item.motion, player == nil, let drive = model.drive {
                    Button("Play", systemImage: "livephoto.play") { start(motion, on: drive, sound: false) }
                }
                switch model.saves[item.id] {
                case .saved, .alreadyThere, .saving: EmptyView()
                default:
                    Button("Save to iPhone", systemImage: "square.and.arrow.down") { Task { await model.save(item) } }
                        .disabled(!model.canSave)
                }
            }
            .buttonStyle(.bordered).controlSize(.large)
            if model.saves[item.id] == nil, model.mayMissDuplicates {
                Text("This iPhone's photos have not been matched with the drive yet, so this one may already be here. A backup matches them.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
    }

    private func play(_ item: GalleryItem, on drive: ConnectedDrive) { start(item.file, on: drive, sound: true) }

    private func start(_ file: FileRecord, on drive: ConnectedDrive, sound: Bool) {
        // Videos are heard even in silent mode, because the user asked to play them.
        try? AVAudioSession.sharedInstance().setCategory(sound ? .playback : .ambient)
        let new = AVPlayer(playerItem: AVPlayerItem(asset: DriveImages.movie(file, on: drive)))
        new.allowsExternalPlayback = false
        player = new
        new.play()
    }

    private func stop() {
        player?.pause()
        player = nil
    }
}

private struct Page: View {
    let item: GalleryItem
    let drive: ConnectedDrive
    let isNear: Bool
    let player: AVPlayer?
    let play: () -> Void
    @State private var image: UIImage?
    @State private var isMissing = false

    var body: some View {
        ZStack {
            Color.black
            if let player {
                VideoPlayer(player: player)
            } else if let image = image ?? DriveImages.shared.cached(item) {
                if item.isVideo {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    ZoomImage(image: image).accessibilityElement().accessibilityLabel(describe(item)).accessibilityAddTraits(.isImage)
                }
            } else if isMissing {
                ContentUnavailableView(
                    "Cannot be shown", systemImage: "photo.badge.exclamationmark",
                    description: Text("The file may have been moved or deleted on a computer, or iPhone cannot display it."))
            } else {
                ProgressView()
            }
            if item.isVideo, player == nil {
                Button(action: play) {
                    Image(systemName: "play.circle.fill").font(.system(size: 72)).symbolRenderingMode(.hierarchical).foregroundStyle(.white)
                }
                .accessibilityLabel("Play video")
            }
        }
        .task(id: isNear) {
            guard isNear else { image = nil; return }
            let found = await DriveImages.shared.full(item, on: drive)
            guard !Task.isCancelled else { return }
            image = found
            isMissing = found == nil
        }
    }
}

/// Pinch or double-tap to zoom. SwiftUI has nothing that also lets a swipe turn the page.
private struct ZoomImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomView { ZoomView() }
    func updateUIView(_ view: ZoomView, context: Context) { view.picture.image = image }
}

private final class ZoomView: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    private var shownSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        picture.contentMode = .scaleAspectFit
        addSubview(picture)
        delegate = self
        maximumZoomScale = 6
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggle))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != shownSize else { return }
        shownSize = bounds.size
        zoomScale = 1
        picture.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    @objc private func toggle(_ tap: UITapGestureRecognizer) {
        if zoomScale > 1 { setZoomScale(1, animated: true); return }
        let point = tap.location(in: picture), size = CGSize(width: bounds.width / 3, height: bounds.height / 3)
        zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }
}
