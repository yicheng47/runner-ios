import SwiftUI

struct PhotoTray: View {
    let draft: PhotoDraft
    var sources: PhotoSources?
    @State private var preview: PhotoDraft.Item?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(draft.items.enumerated()), id: \.element.id) { index, item in
                        tile(item, position: index + 1)
                    }
                    if let sources, draft.remaining > 0, !draft.locked, !draft.unconfirmed {
                        Menu {
                            PhotoSourceButtons(sources: sources, limit: draft.remaining)
                        } label: {
                            Image(systemName: "plus").foregroundStyle(Palette.secondary)
                                .frame(width: 74, height: 74)
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.lineStrong))
                        }.accessibilityLabel("Add photos")
                    }
                }
            }.scrollIndicators(.hidden)
            if draft.overTotal {
                Text("\(PreparedPhoto.size(draft.total)) · Limit 32 MiB").foregroundStyle(Palette.warning)
            }
            if let notice = draft.notice { Text(verbatim: notice).foregroundStyle(Palette.warning) }
        }
        .font(.caption)
        .sheet(item: $preview) { item in
            NavigationStack {
                if let photo = item.photo, let image = UIImage(data: photo.data) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .navigationTitle(photo.name).navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Done") { preview = nil } }
                }
            }
        }
    }

    private func tile(_ item: PhotoDraft.Item, position: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Button { preview = item } label: {
                    Group {
                        if item.preparing { ProgressView() }
                        else if let photo = item.photo {
                            Image(decorative: photo.thumbnail, scale: 1).resizable().scaledToFill()
                        } else { Image(systemName: "exclamationmark.triangle") }
                    }
                    .frame(width: 74, height: 74)
                    .background(Palette.raised).clipShape(RoundedRectangle(cornerRadius: 11))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Palette.line))
                }
                .disabled(item.photo == nil || draft.locked)
                .accessibilityLabel("Preview photo \(position) of \(draft.items.count)")
                .accessibilityValue(item.photo.map { $0.name + ", " + PreparedPhoto.size($0.data.count) } ?? "")
                if !draft.locked && !draft.unconfirmed {
                    Button { draft.remove(item.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white).frame(width: 24, height: 24).background(.black.opacity(0.8), in: Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.7))).padding(3)
                            .frame(width: 44, height: 44, alignment: .topTrailing).contentShape(Rectangle())
                    }.accessibilityLabel("Remove photo \(position) of \(draft.items.count)")
                }
            }
            if let photo = item.photo, photo.limit != nil || draft.overTotal {
                Text(verbatim: photo.name).lineLimit(1).frame(maxWidth: 200, alignment: .leading)
                Text(verbatim: "\(photo.width) × \(photo.height) · \(PreparedPhoto.size(photo.data.count))")
                if let limit = photo.limit { Text(verbatim: limit).foregroundStyle(Palette.warning) }
                Button("Use smaller copy") { draft.shrink(item.id) }
                    .foregroundStyle(Palette.accent).frame(minHeight: 44).disabled(item.preparing)
                    .accessibilityLabel("Use smaller copy of photo \(position)")
            } else if !item.preparing && item.photo == nil {
                Text("Choose a PNG, JPEG or HEIC photo.").foregroundStyle(Palette.warning).frame(width: 170)
            }
        }.buttonStyle(.plain)
    }
}

struct PhotoTransferStatus: View {
    let draft: PhotoDraft
    var terminal = false
    var setAside: (() -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let progress = draft.progress {
                HStack {
                    Image(systemName: "square.and.arrow.up").foregroundStyle(Palette.accent)
                    Text("\(progress.item) of \(draft.items.count)").bold()
                    Text("\(PreparedPhoto.size(progress.bytes)) of \(PreparedPhoto.size(progress.total))").foregroundStyle(Palette.secondary)
                    Spacer(minLength: 0)
                    Button("Cancel") { draft.cancel() }.foregroundStyle(Palette.accent).frame(minHeight: 44)
                }
                ProgressView(value: Double(progress.bytes), total: Double(progress.total)).tint(Palette.accent)
            } else if draft.confirming {
                HStack { ProgressView(); Text("Waiting for confirmation…") }.frame(minHeight: 44)
            } else if draft.unconfirmed {
                Text(terminal ? AppLocale.string("Delivery unconfirmed. Check the prompt before retrying.") :
                     AppLocale.string("Delivery unconfirmed. Check the Feed before retrying.")).foregroundStyle(Palette.warning)
                HStack {
                    Button("I checked") { draft.checkedDestination() }
                    Spacer()
                    if let setAside { Button("Set aside", action: setAside) }
                }.frame(minHeight: 44).foregroundStyle(Palette.accent)
            } else if let failure = draft.failure {
                Text(verbatim: failure).foregroundStyle(Palette.danger)
            }
        }.font(.subheadline).buttonStyle(.plain)
    }
}
