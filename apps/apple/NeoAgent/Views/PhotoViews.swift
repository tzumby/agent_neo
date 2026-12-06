import AgentAPI
import ChatCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import UIKit
#endif

// Photos attached to a message (docs/photos.md): the composer's paperclip,
// the thumbnails of the photos waiting to go, and the photos of a message
// sent. The store shrinks and uploads them (ChatStore.attach).

/// The composer's paperclip. On the iPhone: the photo library or the
/// camera; on the Mac: files (or the Photos library). Off, saying why, for a
/// model that can't see photos.
struct PhotoAttachButton: View {
    /// The chat model sees photos, the desktop is reachable and there's room.
    let enabled: Bool
    let help: String
    let onPick: ([Data]) -> Void
    @State private var picking = false
    @State private var picked: [PhotosPickerItem] = []
    #if os(iOS)
        @State private var shooting = false
    #else
        @State private var choosingFiles = false
    #endif

    var body: some View {
        Menu {
            #if os(iOS)
                Button("Photo Library", systemImage: "photo.on.rectangle") { picking = true }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Take Photo", systemImage: "camera") { shooting = true }
                }
            #else
                Button("Choose Files…", systemImage: "folder") { choosingFiles = true }
                Button("Photos Library…", systemImage: "photo.on.rectangle") { picking = true }
            #endif
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(help)
        .photosPicker(
            isPresented: $picking, selection: $picked, maxSelectionCount: Photos.perMessage, matching: .images,
            preferredItemEncoding: .current
        )
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task {
                var images: [Data] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) { images.append(data) }
                }
                onPick(images)
            }
        }
        #if os(iOS)
            .fullScreenCover(isPresented: $shooting) {
                CameraPicker { image in
                    if let data = image.jpegData(compressionQuality: 0.95) { onPick([data]) }
                }
                .ignoresSafeArea()
            }
        #else
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) {
                result in
                guard case .success(let urls) = result else { return }
                onPick(
                    urls.compactMap { url in
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try? Data(contentsOf: url)
                    })
            }
        #endif
    }
}

#if os(iOS)
    /// The camera, full screen: one photo, then back to the chat.
    private struct CameraPicker: UIViewControllerRepresentable {
        let onShot: (UIImage) -> Void
        @Environment(\.dismiss) private var dismiss

        func makeUIViewController(context: Context) -> UIImagePickerController {
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.delegate = context.coordinator
            return picker
        }

        func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        @MainActor
        final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
            let parent: CameraPicker
            init(_ parent: CameraPicker) { self.parent = parent }

            func imagePickerController(
                _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
            ) {
                if let image = info[.originalImage] as? UIImage { parent.onShot(image) }
                parent.dismiss()
            }

            func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
        }
    }
#endif

/// The photos waiting to go with the message, above its text: each with a
/// spinner until it's uploaded, and its ✕.
struct DraftPhotoTray: View {
    let photos: [DraftPhoto]
    /// The chat model can't see them: they wait, and the tray says why.
    let held: String?
    let onRemove: (DraftPhoto.ID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                        thumbnail(photo, number: index + 1)
                    }
                }
                .padding(.top, 2)
            }
            if let held {
                Label(held, systemImage: "exclamationmark.triangle")
                    .font(.app(.footnote))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func thumbnail(_ photo: DraftPhoto, number: Int) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Theme.inset)
            if let image = photo.jpeg.flatMap(Self.image) {
                image.resizable().scaledToFill().opacity(photo.ready ? 1 : 0.5)
            }
            if !photo.ready { ProgressView().controlSize(.small) }
        }
        .frame(width: 64, height: 64)
        .clipShape(.rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairline, lineWidth: 0.5))
        .overlay(alignment: .topTrailing) {
            Button {
                onRemove(photo.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(.black.opacity(0.6), in: .circle)
                    .contentShape(.circle.inset(by: -6))
            }
            .buttonStyle(.plain)
            .padding(4)
            .accessibilityLabel("Remove photo \(number)")
            .help("Remove")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(photo.ready ? "Photo \(number)" : "Photo \(number), uploading")
    }

    /// A thumbnail from the JPEG about to go (small: shrunk already).
    private static func image(_ jpeg: Data) -> Image? {
        #if os(iOS)
            UIImage(data: jpeg).map { Image(uiImage: $0) }
        #else
            NSImage(data: jpeg).map { Image(nsImage: $0) }
        #endif
    }
}

/// The photos of a message the user sent, from the desktop: one at its own
/// shape, several as squares, from the right.
struct SentPhotos: View {
    let ids: [String]

    var body: some View {
        Group {
            if ids.count == 1, let id = ids.first {
                RemoteImage(path: PhotoID.path(id), aspectRatio: 4.0 / 3.0)
                    .frame(maxWidth: 240, maxHeight: 320)
            } else {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(96), spacing: 6), count: min(3, ids.count)), spacing: 6
                ) {
                    ForEach(ids, id: \.self) { id in
                        RemoteImage(path: PhotoID.path(id), fill: true)
                            .frame(width: 96, height: 96)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ids.count == 1 ? "A photo you sent" : "\(ids.count) photos you sent")
    }
}

extension View {
    /// Images pasted (⌘V) or dropped on the Mac's composer go with the message.
    @ViewBuilder
    func takesPhotos(enabled: Bool, _ onPhotos: @escaping ([Data]) -> Void) -> some View {
        #if os(macOS)
            self
                .onPasteCommand(of: [.image]) { providers in
                    guard enabled else { return }
                    Task { onPhotos(await PhotoProviders.load(providers)) }
                }
                .onDrop(of: [.image], isTargeted: nil) { providers in
                    guard enabled else { return false }
                    Task { onPhotos(await PhotoProviders.load(providers)) }
                    return true
                }
        #else
            self
        #endif
    }
}

#if os(macOS)
    /// What was pasted or dropped, as image data, in order; what isn't an image is skipped.
    private enum PhotoProviders {
        @MainActor
        static func load(_ providers: [NSItemProvider]) async -> [Data] {
            var images: [Data] = []
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                let data: Data? = await withCheckedContinuation { done in
                    _ = provider.loadDataRepresentation(for: .image) { data, _ in done.resume(returning: data) }
                }
                if let data { images.append(data) }
            }
            return images
        }
    }
#endif
