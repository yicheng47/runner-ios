import Photos
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class FeedCellVisibility {
    var visible = false
}

struct FeedGallery: Identifiable {
    let id: FeedID
    let images: [Companion.FeedAttachment]
    let selected: UInt32
}

struct FeedPhotos: View {
    let event: DemoFeedEvent
    let mission: MissionID
    let host: HostStore
    let visibility: FeedCellVisibility
    let open: (FeedGallery) -> Void

    var body: some View {
        let readable = host.activeFeatures.canReadPhotos
        let images = event.images
        let count = readable ? event.otherCount : max(event.attachmentCount, event.attachments.count)
        if readable && !images.isEmpty {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(images, id: \.index) { photo in
                        FeedThumbnail(photo: photo, host: host, visible: visibility.visible,
                                      key: .init(mission: mission, event: event.id.local, index: photo.index, variant: .thumbnail)) {
                            open(FeedGallery(id: event.id, images: images.filter { $0.missing != true }, selected: photo.index))
                        }
                    }
                }
            }
            .frame(height: images.map(\.previewSize.height).max())
            .scrollIndicators(.hidden)
        }
        if count > 0 {
            let name = host.computer.name
            Label(count == 1 ? AppLocale.string("1 attachment on \(name)") : AppLocale.string("\(count) attachments on \(name)"),
                  systemImage: "paperclip")
                .font(.subheadline).padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
            if !readable && (host.photoGeneration != nil || !host.lastFeatures.isEmpty) {
                Text("Update Runner on \(name) to view or send photos in Feed.").font(.caption).foregroundStyle(Palette.secondary)
            }
        }
    }
}

private struct FeedImageRequest: Equatable {
    let key: FeedImageKey
    let generation: UInt64?
    let epoch: Int
    let retry: Int

    @MainActor func load(from host: HostStore) async throws -> LoadedFeedImage {
        let data: Data
        if let cached = host.feedImages.cached(key) {
            data = cached
        } else {
            guard let generation, host.features.canReadPhotos else { throw RouteFailure(state: .disconnected) }
            data = try await host.feedImages.load(key, on: host.connection, generation: generation)
            guard host.photoGeneration == generation else { throw CancellationError() }
        }
        guard !Task.isCancelled, host.feedImages.epoch == epoch else { throw CancellationError() }
        guard let image = UIImage(data: data) else { throw PhotoError.invalidReply }
        return LoadedFeedImage(request: self, image: image, data: data)
    }
}

private struct LoadedFeedImage {
    let request: FeedImageRequest
    let image: UIImage
    let data: Data

    func matches(_ other: FeedImageRequest) -> Bool {
        request.key == other.key && request.epoch == other.epoch
    }
}

private struct FeedThumbnail: View {
    let photo: Companion.FeedAttachment
    let host: HostStore
    let visible: Bool
    let key: FeedImageKey
    let open: () -> Void
    @State private var loaded: LoadedFeedImage?
    @State private var failed = false
    @State private var retry = 0
    @State private var inFrame = false

    var body: some View {
        let size = photo.previewSize
        let request = FeedImageRequest(key: key, generation: visible && inFrame ? host.photoGeneration : nil,
                                       epoch: host.feedImages.epoch, retry: retry)
        Group {
            if photo.missing == true {
                Label("Photo missing", systemImage: "photo.badge.exclamationmark").font(.caption)
            } else if let loaded, loaded.matches(request) {
                Button(action: open) {
                    Image(uiImage: loaded.image).resizable().scaledToFit()
                }.accessibilityLabel(photo.name ?? AppLocale.string("Open photo"))
            } else if failed {
                Button("Retry", systemImage: "arrow.clockwise") { retry += 1 }
            } else { ProgressView() }
        }
        .buttonStyle(.plain)
        .frame(width: size.width, height: size.height)
        .background(Palette.panel).clipShape(RoundedRectangle(cornerRadius: 12))
        .onScrollVisibilityChange(threshold: 0.01) { inFrame = $0 }
        .task(id: request) {
            guard loaded?.matches(request) != true else { return }
            loaded = nil
            failed = false
            guard photo.missing != true, (visible && inFrame) || host.feedImages.cached(key) != nil else { return }
            do {
                let image = try await request.load(from: host)
                if !Task.isCancelled { loaded = image }
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

struct FeedPhotoViewer: View {
    let gallery: FeedGallery
    let mission: MissionID
    let host: HostStore
    @Environment(\.dismiss) private var dismiss
    @State private var selected: UInt32
    @State private var original: LoadedFeedImage?
    @State private var failed = false
    @State private var retry = 0
    @State private var sharing = false
    @State private var notice: String?
    @State private var saving = false

    init(gallery: FeedGallery, mission: MissionID, host: HostStore) {
        self.gallery = gallery
        self.mission = mission
        self.host = host
        _selected = State(initialValue: gallery.selected)
    }

    var body: some View {
        let images = gallery.images
        let position = images.firstIndex { $0.index == selected } ?? 0
        let key = FeedImageKey(mission: mission, event: gallery.id.local, index: selected, variant: .original)
        let request = FeedImageRequest(key: key, generation: host.photoGeneration, epoch: host.feedImages.epoch, retry: retry)
        let loaded = original?.matches(request) == true ? original : nil
        VStack(spacing: 0) {
            HStack {
                Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly).frame(width: 44, height: 44)
                VStack {
                    Text(verbatim: images[position].name ?? "").lineLimit(1)
                    Text("\(position + 1) of \(images.count)").font(.caption).foregroundStyle(Palette.secondary)
                }.frame(maxWidth: .infinity)
                Button("Share", systemImage: "square.and.arrow.up") { sharing = true }
                    .labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(loaded == nil)
            }.padding(8)
            TabView(selection: $selected) {
                ForEach(images, id: \.index) { photo in
                    Group {
                        if photo.index == selected, let loaded {
                            ZoomableImage(image: loaded.image).accessibilityLabel(photo.name ?? AppLocale.string("Photo"))
                        } else if failed {
                            Button("Retry", systemImage: "arrow.clockwise") { retry += 1 }
                        } else { ProgressView() }
                    }.tag(photo.index)
                }
            }.tabViewStyle(.page(indexDisplayMode: .never)).background(.black)
            if let notice { Text(verbatim: notice).font(.caption).padding(.top, 6) }
            HStack {
                Button("Previous photo", systemImage: "chevron.left") {
                    selected = images[position - 1].index
                }.labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(position == 0)
                Spacer()
                Button("Save image", systemImage: "square.and.arrow.down") {
                    if let loaded { Task { await save(loaded.data) } }
                }.frame(minHeight: 44).disabled(loaded == nil || saving).foregroundStyle(Palette.accent)
                Spacer()
                Button("Next photo", systemImage: "chevron.right") {
                    selected = images[position + 1].index
                }.labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(position + 1 == images.count)
            }.padding(12)
        }.foregroundStyle(Palette.text).background(Palette.background)
        .sheet(isPresented: $sharing) { if let loaded { ShareOriginal(data: loaded.data) } }
        .onChange(of: host.feedImages.epoch) { dismiss() }
        .task(id: request) {
            guard original?.matches(request) != true else { return }
            original = nil
            notice = nil
            failed = false
            do {
                let image = try await request.load(from: host)
                if !Task.isCancelled { original = image }
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    private func save(_ data: Data) async {
        saving = true
        defer { saving = false }
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else {
            notice = AppLocale.string("Allow Runner to add photos in Settings to save this image.")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            notice = AppLocale.string("Image saved")
        } catch { notice = AppLocale.string("Couldn’t save this image.") }
    }
}

private struct ShareOriginal: UIViewControllerRepresentable {
    let data: Data
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let type = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) as String?
        let provider = NSItemProvider(item: data as NSData, typeIdentifier: type ?? UTType.image.identifier)
        return UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: [provider]))
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> ZoomView { ZoomView(image: image) }
    func updateUIView(_ view: ZoomView, context: Context) {}

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        let photo: UIImageView
        init(image: UIImage) {
            photo = UIImageView(image: image)
            super.init(frame: .zero)
            photo.contentMode = .scaleAspectFit
            addSubview(photo)
            delegate = self
            maximumZoomScale = 6
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
        }
        required init?(coder: NSCoder) { nil }
        override func layoutSubviews() {
            super.layoutSubviews()
            if zoomScale == 1 { photo.frame = bounds; contentSize = bounds.size }
        }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
    }
}
