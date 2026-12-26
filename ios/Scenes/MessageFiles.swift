import PhotosUI
import SwiftUI

/// Where what goes with a message comes from.
enum FileSource: CaseIterable {
    case camera, photos, files

    var title: LocalizedStringKey {
        switch self {
        case .camera: "Camera"
        case .photos: "Photos"
        case .files: "Files"
        }
    }

    var icon: Image {
        switch self {
        case .camera: Image("Menu/camera")
        case .photos: Image("Menu/photos")
        case .files: Image("Menu/files")
        }
    }

    @MainActor var available: Bool { self != .camera || UIImagePickerController.isSourceTypeAvailable(.camera) }
}

/// Shows the picker asked for, and hands on what was picked in it.
struct FilePicking: ViewModifier {
    @Binding var source: FileSource?
    let most: Int
    let add: ([DraftFile]) -> Void
    @State private var photos: [PhotosPickerItem] = []

    private func shows(_ which: FileSource) -> Binding<Bool> {
        Binding(get: { source == which }, set: { if !$0, source == which { source = nil } })
    }

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: shows(.photos), selection: $photos, maxSelectionCount: max(1, most), selectionBehavior: .ordered, matching: .images)
            .onChange(of: photos) {
                guard !photos.isEmpty else { return }
                add(photos.map { photo in
                    DraftFile(name: "Photo.jpg") {
                        guard let data = try await photo.loadTransferable(type: Data.self) else { throw RemoteError(message: "Couldn’t read this photo.") }
                        return try await Task.detached { try DraftFile.photo(data) }.value
                    }
                })
                photos = []
            }
            .fileImporter(isPresented: shows(.files), allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                add(((try? result.get()) ?? []).map { url in
                    DraftFile(name: url.lastPathComponent) { try await Task.detached { try Self.read(url) }.value }
                })
            }
            .fullScreenCover(isPresented: shows(.camera)) {
                Camera { image in
                    source = nil
                    if let image { add([DraftFile(name: "Photo.jpg") { try await Task.detached { try DraftFile.photo(image.jpegData(compressionQuality: 0.95) ?? Data()) }.value }]) }
                }
                .ignoresSafeArea()
            }
    }

    private nonisolated static func read(_ url: URL) throws -> Data {
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        // One in iCloud comes down as it is read.
        var data = Data(), failure: NSError?, refused: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, error: &failure) { url in
            do {
                if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > DraftFile.limit { throw RemoteError(message: "Files can be up to 25 MB each.") }
                data = try Data(contentsOf: url)
            } catch { refused = error }
        }
        if let error = failure ?? refused { throw error }
        return data
    }
}

private struct Camera: UIViewControllerRepresentable {
    let taken: (UIImage?) -> Void

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let taken: (UIImage?) -> Void
        init(taken: @escaping (UIImage?) -> Void) { self.taken = taken }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            taken(info[.originalImage] as? UIImage)
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { taken(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(taken: taken) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.delegate = context.coordinator
        return camera
    }
    func updateUIViewController(_ camera: UIImagePickerController, context: Context) {}
}

/// What goes with the message, over its words: a photo as itself, another file by its name, each with how far it is on its way.
struct FileStrip: View {
    let files: [DraftFile]
    let retry: (DraftFile) -> Void
    let remove: (DraftFile) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(files) { file in
                    chip(file).transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
            }.padding(4)
        }
        .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func chip(_ file: DraftFile) -> some View {
        Group {
            if let preview = file.preview {
                Image(uiImage: preview).resizable().scaledToFill().frame(width: 60, height: 60)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "doc").foregroundStyle(.secondary)
                    Text(file.name).font(.footnote).lineLimit(2).truncationMode(.middle)
                }
                .padding(.leading, 12).padding(.trailing, 28).frame(maxWidth: 190).frame(height: 60)
            }
        }
        .background(Color(uiColor: .tertiarySystemFill)).overlay { progress(file) }.clipShape(.rect(cornerRadius: 14))
        .overlay(alignment: .topTrailing) {
            Button { remove(file) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 20, height: 20).background(.black.opacity(0.6), in: .circle).padding(4).contentShape(.rect)
            }.accessibilityLabel("Remove \(file.name)")
        }
        .accessibilityElement(children: .contain).accessibilityLabel(file.name)
    }

    @ViewBuilder private func progress(_ file: DraftFile) -> some View {
        switch file.state {
        case .there: EmptyView()
        case .sending(let part):
            ZStack {
                Color.black.opacity(0.3)
                Circle().stroke(.white.opacity(0.35), lineWidth: 2.5).frame(width: 22, height: 22)
                Circle().trim(from: 0, to: max(0.06, part)).stroke(.white, style: .init(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90)).frame(width: 22, height: 22).animation(.linear(duration: 0.2), value: part)
            }.accessibilityLabel("Sending to the Mac")
        case .failed(let why):
            Button { retry(file) } label: {
                Color.black.opacity(0.45).overlay { Image(systemName: "arrow.clockwise").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white) }
            }.accessibilityLabel("Try again").accessibilityHint(why)
        }
    }
}
