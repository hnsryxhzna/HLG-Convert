import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class Model: ObservableObject {
    @Published var preview: CGImage?
    @Published var sourceURL: URL?
    @Published var isBusy = false
    @Published var isDropTarget = false
    @Published var error: String?
    @Published var savedURL: URL?
    @Published var format = OutputFormat.png
    @Published private(set) var result: ConvertedImage?

    func open() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.heic, .heif] + ["hif", "heif"].compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose an HLG image (.HIF, .HEIC, .HEIF)"
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }

    func load(_ url: URL) {
        guard !isBusy else { return }
        isBusy = true
        savedURL = nil
        result = nil
        preview = nil
        sourceURL = url
        Task {
            do {
                let (image, small) = try await Task.detached(priority: .userInitiated) {
                    let image = try HLGConverter.convert(url)
                    return (image, image.preview(maxDimension: 2560))
                }.value
                result = image
                preview = small
            } catch {
                sourceURL = nil
                self.error = error.localizedDescription
            }
            isBusy = false
        }
    }

    func save() {
        guard let result, let sourceURL, !isBusy else { return }
        let format = format
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.type]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = sourceURL.deletingPathExtension().lastPathComponent + "_sRGB"
        panel.directoryURL = sourceURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isBusy = true
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try result.write(to: url, format: format)
                }.value
                savedURL = url
            } catch {
                self.error = error.localizedDescription
            }
            isBusy = false
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let preview = model.preview {
                    Image(decorative: preview, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(12)
                        .accessibilityLabel("Converted image preview")
                } else if !model.isBusy {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.badge.arrow.down")
                            .font(.system(size: 52, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("Drop an HLG image here").font(.title2)
                        Text("HIF, HEIC or HEIF with a Rec. ITU-R BT.2100 HLG profile")
                            .foregroundStyle(.secondary)
                        Button("Choose Image…") { model.open() }
                            .controlSize(.large)
                            .padding(.top, 4)
                    }
                    .padding()
                }
                if model.isBusy {
                    ProgressView(model.result == nil ? "Converting…" : "Saving…")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if model.isDropTarget {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                        .padding(6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .dropDestination(for: URL.self) { urls, _ in
                guard !model.isBusy else { return false }
                guard urls.count == 1, urls[0].isFileURL else {
                    model.error = "Please drop one image at a time."
                    return false
                }
                model.load(urls[0])
                return true
            } isTargeted: { model.isDropTarget = $0 }

            Divider()
            HStack(spacing: 12) {
                status
                Spacer()
                Picker("Format:", selection: $model.format) {
                    ForEach(OutputFormat.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                Button("Save…") { model.save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.result == nil || model.isBusy)
            }
            .padding(12)
            .background(.bar)
        }
        .frame(minWidth: 680, minHeight: 460)
        .toolbar {
            Button { model.open() } label: { Label("Open", systemImage: "folder") }
                .help("Open an HLG image")
                .disabled(model.isBusy)
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
    }

    @ViewBuilder private var status: some View {
        if let saved = model.savedURL {
            Label("Saved \(saved.lastPathComponent)", systemImage: "checkmark.circle.fill")
                .lineLimit(1).truncationMode(.middle)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                .buttonStyle(.link)
        } else if let url = model.sourceURL {
            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            if let r = model.result {
                Text(verbatim: "\(r.width) × \(r.height)").foregroundStyle(.secondary)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct HLGConvertApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        Window("HLG Convert", id: "main") { ContentView(model: model) }
            .defaultSize(width: 960, height: 680)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("Open…") { model.open() }
                        .keyboardShortcut("o").disabled(model.isBusy)
                }
                CommandGroup(replacing: .saveItem) {
                    Button("Save…") { model.save() }
                        .keyboardShortcut("s").disabled(model.result == nil || model.isBusy)
                }
            }
    }
}
