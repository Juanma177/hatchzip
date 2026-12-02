import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct HatchZipApp: App {
    @StateObject private var library = Library()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(library)
                .onOpenURL { url in library.receive(url) }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var library: Library
    @Environment(\.scenePhase) private var scenePhase
    @State private var importing = false
    @State private var pickingFolder = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(library.folders) { folder in
                    FolderSection(folder: folder)
                }
                Section {
                    Text("HatchZip extracts an archive from its end and cuts each finished part off the archive file, so you only need free space for the extracted files, not for the archive and the files together.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("HatchZip")
            .navigationDestination(for: ArchiveFile.self) { file in
                ArchiveView(file: file)
            }
            .refreshable { library.refresh() }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { importing = true } label: {
                            Label("Move archives into HatchZip…", systemImage: "square.and.arrow.down")
                        }
                        Button { pickingFolder = true } label: {
                            Label("Add a folder…", systemImage: "folder.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add")
                }
            }
            // Two importers on one view don't both work, so each has its own anchor.
            .background(
                Color.clear.fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                    if case .success(let urls) = result { library.importFiles(urls) }
                }
            )
            .background(
                Color.clear.fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                    if case .success(let urls) = result, let url = urls.first { library.addFolder(url) }
                }
            )
            .sheet(isPresented: $showSettings) { SettingsView() }
            .alert("HatchZip", isPresented: Binding(
                get: { library.message != nil },
                set: { if !$0 { library.message = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(library.message ?? "")
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { library.refresh() }
        }
    }
}

struct FolderSection: View {
    let folder: Folder
    @EnvironmentObject private var library: Library
    @State private var files: [ArchiveFile] = []

    var body: some View {
        Section {
            if files.isEmpty {
                Text(!folder.isHome
                     ? "No archives in this folder."
                     : Library.inLiveContainer
                     ? "No archives yet. Tap + to move some here, or to add the folder they are in. Show in Files opens this folder, inside LiveContainer's data."
                     : "No archives yet. In the Files app, put them in On My iPhone > HatchZip, or tap + to move some here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if folder.isHome {
                    Button("Show in Files") { openInFiles(folder.url) }
                        .font(.footnote)
                }
            }
            ForEach(files) { file in
                NavigationLink(value: file) { ArchiveRow(file: file) }
            }
        } header: {
            HStack {
                Label(folder.name, systemImage: folder.isHome ? "iphone" : "folder")
                Spacer()
                if !folder.isHome {
                    Button("Remove") { library.removeFolder(folder) }
                        .font(.caption)
                }
            }
        }
        .task(id: library.revision) {
            files = Library.archives(in: folder.url)
        }
    }
}

struct ArchiveRow: View {
    let file: ArchiveFile

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: file.interrupted ? "exclamationmark.arrow.circlepath" : "doc.zipper")
                .font(.title2)
                .foregroundStyle(file.inProgress ? Color.orange : Color.accentColor)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(2)
                if file.interrupted {
                    Text("Interrupted: tap to finish").font(.caption).foregroundStyle(.orange)
                } else if file.inProgress {
                    Text("\(Format.bytes(UInt64(max(0, file.size)))) left · partially extracted")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    Text(Format.bytes(UInt64(max(0, file.size)))).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Settings.reserveKey) private var reserveGB = Settings.defaultReserveGB

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $reserveGB, in: 0...20, step: 0.5) {
                        HStack {
                            Text("Reserved space")
                            Spacer()
                            Text(String(format: "%.1f GB", reserveGB)).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Free space every extraction leaves untouched, so the iPhone itself never runs out of room.")
                }
                Section {
                    Button("Open the HatchZip folder in Files") {
                        openInFiles(Library.documents)
                    }
                } footer: {
                    Text("Keep HatchZip open while it extracts. If you leave the app, the extraction pauses; it resumes from where it stopped the next time you tap Extract.")
                }
                Section {
                    Link("HatchZip on GitHub", destination: URL(string: "https://github.com/xevrion/hatchzip")!)
                } footer: {
                    Text("An unofficial iOS port of HatchZip. HatchZip is MIT or Apache-2.0 licensed.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// Opens the Files app at a folder.
func openInFiles(_ url: URL) {
    var components = URLComponents()
    components.scheme = "shareddocuments"
    components.path = url.path
    if let link = components.url {
        UIApplication.shared.open(link)
    }
}
