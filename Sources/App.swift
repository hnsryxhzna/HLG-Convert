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
        ZStack {
            if let preview = model.preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .accessibilityLabel("Converted image preview")
            } else if !model.isBusy {
                welcome
            }
            if model.isBusy {
                ProgressView(model.result == nil ? "Converting…" : "Saving…")
                    .padding(24)
                    .glassEffect(.regular, in: .rect(cornerRadius: 24))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.result != nil { controls }
        }
        .overlay {
            if model.isDropTarget {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(8)
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy else { return false }
            guard urls.count == 1, urls[0].isFileURL else {
                model.error = "Please drop one image at a time."
                return false
            }
            model.load(urls[0])
            return true
        } isTargeted: { model.isDropTarget = $0 }
        .frame(minWidth: 680, minHeight: 460)
        .navigationTitle(model.sourceURL?.lastPathComponent ?? "HLG Convert")
        .navigationSubtitle(model.result.map { "\(String($0.width)) × \(String($0.height))" } ?? "")
        .toolbar {
            Button { model.open() } label: { Label("Open", systemImage: "folder") }
                .help("Open an HLG image")
                .disabled(model.isBusy)
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .animation(.smooth, value: model.isBusy)
        .animation(.smooth, value: model.savedURL)
        .alert("Something went wrong", isPresented: Binding(
            get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.arrow.down")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.secondary)
            Text("Drop an HLG image here").font(.title2)
            Text("HIF, HEIC or HEIF with a Rec. ITU-R BT.2100 HLG profile")
                .foregroundStyle(.secondary)
            Button("Choose Image…") { model.open() }
                .buttonStyle(.glassProminent)
                .controlSize(.extraLarge)
                .padding(.top, 8)
        }
        .padding(40)
        .glassEffect(.regular, in: .rect(cornerRadius: 32))
        .padding()
    }

    private var controls: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                if let saved = model.savedURL {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([saved]) } label: {
                        Label("Show in Finder", systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(.glass)
                    .help("Saved as \(saved.lastPathComponent)")
                }
                Menu {
                    Picker("Format", selection: $model.format) {
                        ForEach(OutputFormat.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Text(model.format.rawValue)
                }
                .menuStyle(.button)
                .buttonStyle(.glass)
                .fixedSize()
                .accessibilityLabel("Format")
                Button { model.save() } label: { Label("Save…", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.glassProminent)
            }
            .controlSize(.extraLarge)
            .disabled(model.isBusy)
        }
        .padding(.top, 4)
        .padding(.bottom, 18)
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
