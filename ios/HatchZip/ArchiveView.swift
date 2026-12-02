import SwiftUI
import UIKit

enum Stage {
    case opening
    case needsPassword(wrong: Bool)
    case ready
    case extracting
    case paused
    case finished(ExtractResult)
    case failed(String)
}

/// One archive: opens it read only, shows whether it fits, then runs the
/// extraction on a background thread while polling the engine's progress.
final class ArchiveModel: ObservableObject {
    let file: ArchiveFile
    @Published var stage: Stage = .opening
    @Published var info: Inspection?
    @Published var progress = HzProgress()
    @Published var keepArchive = false
    /// 1 replace the files already there, 2 keep them.
    @Published var existingChoice: UInt32 = 1
    /// A refusal that leaves the archive untouched, shown above the button.
    @Published var notice: String?

    private var password: String?
    private var loaded = false
    private var timer: Timer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init(file: ArchiveFile) {
        self.file = file
    }

    /// SwiftUI runs `.task` again whenever the view reappears, such as on
    /// the way back from the contents list.
    func loadOnce() {
        guard !loaded else { return }
        loaded = true
        load()
    }

    func load() {
        stage = .opening
        startPolling()
        let path = file.url.path
        let password = self.password
        let reserve = Settings.reserveBytes
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Engine.inspect(path, password: password, keepFree: reserve)
            DispatchQueue.main.async {
                self.stopPolling()
                self.apply(result)
            }
        }
    }

    private func apply(_ r: Inspection) {
        if r.ok {
            info = r
            keepArchive = r.keep ?? false
            if r.state == "fresh", r.inPlaceRefusal != nil {
                keepArchive = true
            }
            stage = .ready
            return
        }
        switch r.kind {
        case "password_needed": stage = .needsPassword(wrong: false)
        case "wrong_password": stage = .needsPassword(wrong: true)
        default: stage = .failed(r.error ?? "Unknown error.")
        }
    }

    func submit(password: String) {
        self.password = password
        load()
    }

    func extract() {
        notice = nil
        stage = .extracting
        progress = HzProgress()
        UIApplication.shared.isIdleTimerDisabled = true
        // A little time to reach a clean pause if the person leaves the app.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Extract") { [weak self] in
            Engine.stop()
            self?.endBackgroundTask()
        }
        startPolling()
        let path = file.url.path
        let password = self.password
        let keep = keepArchive
        let existing = existingChoice
        let reserve = Settings.reserveBytes
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Engine.extract(path, password: password, keepArchive: keep, existing: existing, keepFree: reserve)
            DispatchQueue.main.async {
                self.finish(result)
            }
        }
    }

    func pause() {
        Engine.stop()
    }

    private func finish(_ r: ExtractResult) {
        stopPolling()
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTask()
        if r.ok {
            stage = r.outcome == "paused" ? .paused : .finished(r)
            return
        }
        switch r.kind {
        case "password_needed":
            stage = .needsPassword(wrong: false)
        case "wrong_password":
            stage = .needsPassword(wrong: true)
        case "no_space", "existing":
            notice = r.error
            stage = .ready
        default:
            var text = r.error ?? "Unknown error."
            if r.saved == true {
                text += "\n\nProgress is saved. Tap Try again to resume."
            }
            stage = .failed(text)
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func startPolling() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.progress = Engine.progress()
        }
        // Common modes, so the progress keeps moving while the list scrolls.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
        progress = Engine.progress()
    }
}

struct ArchiveView: View {
    @EnvironmentObject private var library: Library
    @StateObject private var model: ArchiveModel
    @State private var password = ""

    init(file: ArchiveFile) {
        _model = StateObject(wrappedValue: ArchiveModel(file: file))
    }

    var body: some View {
        Form {
            switch model.stage {
            case .opening:
                openingSection
            case .needsPassword(let wrong):
                passwordSection(wrong: wrong)
            case .ready:
                readySections
            case .extracting:
                extractingSection
            case .paused:
                Section {
                    Label("Paused. Progress is saved.", systemImage: "pause.circle")
                    Button("Resume") { model.extract() }
                }
            case .finished(let result):
                finishedSection(result)
            case .failed(let text):
                Section {
                    Label("Could not extract", systemImage: "xmark.octagon").foregroundStyle(.red)
                    Text(text).font(.callout).textSelection(.enabled)
                    Button("Try again") { model.load() }
                }
            }
        }
        .navigationTitle(model.file.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isBusy)
        .task { model.loadOnce() }
        .onDisappear { library.refresh() }
    }

    private var isBusy: Bool {
        if case .extracting = model.stage { return true }
        return false
    }

    // MARK: Sections

    private var openingSection: some View {
        Section {
            let p = model.progress
            if p.reads_total > 0 {
                ProgressView(value: Double(p.reads_done), total: Double(max(p.reads_total, 1))) {
                    Text("Reading the archive…")
                }
                Text("\(Format.bytes(p.reads_done)) of \(Format.bytes(p.reads_total))")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    ProgressView()
                    Text("Opening…").padding(.leading, 8)
                }
            }
        }
    }

    private func passwordSection(wrong: Bool) -> some View {
        Section {
            SecureField("Password", text: $password)
                .textContentType(.password)
                .onSubmit { model.submit(password: password) }
            Button("Open") { model.submit(password: password) }
                .disabled(password.isEmpty)
        } header: {
            Text("Password")
        } footer: {
            Text(wrong ? "That password is incorrect. Nothing was changed." : "This archive is password protected.")
                .foregroundStyle(wrong ? Color.red : Color.secondary)
        }
    }

    @ViewBuilder
    private var readySections: some View {
        if let info = model.info {
            if info.state == "finishing" {
                Section {
                    Text("Every file of this archive was extracted, but the cleanup was interrupted. Finish it to remove HatchZip's progress files.")
                    Button("Finish") { model.extract() }
                } footer: {
                    if let output = info.output { Text("Files are in \(output)") }
                }
            } else {
                summarySection(info)
                spaceSection(info)
                actionSection(info)
                if let list = info.list, !list.isEmpty {
                    Section {
                        NavigationLink("Contents (\(info.entries ?? list.count))") {
                            EntriesView(entries: list, total: info.entries ?? list.count)
                        }
                    }
                }
            }
        }
    }

    private func summarySection(_ info: Inspection) -> some View {
        Section {
            row("Archive", info.name ?? model.file.name)
            row("Format", info.format ?? "")
            row("Entries", "\(info.entries ?? 0)")
            row("Size extracted", Format.bytes(info.totalSize ?? 0))
            if info.state == "resume" {
                row("Left to extract", Format.bytes(info.remaining ?? 0))
            }
            if info.encrypted == true {
                row("Encrypted", "Yes")
            }
            if let output = info.output {
                row("Extracts to", (output as NSString).lastPathComponent)
            }
        } footer: {
            if info.state == "resume" {
                Text(info.keep == true
                     ? "This extraction was started and keeps the archive. Tap Resume to continue."
                     : "This extraction was started in place, so part of the archive is already gone. Tap Resume to continue.")
            }
        }
    }

    private func spaceSection(_ info: Inspection) -> some View {
        let plan = (model.keepArchive && info.state == "fresh" ? info.planKeep : info.plan) ?? SpacePlan()
        return Section {
            row("Free space", Format.bytes(plan.free))
            row("Needs", Format.bytes(plan.needed))
            row("Reserved", Format.bytes(plan.keepFree))
            if plan.fits {
                row("Free afterwards", Format.bytes(plan.freeAfter))
            }
            Label(plan.fits ? "It fits." : "Not enough free space.",
                  systemImage: plan.fits ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(plan.fits ? Color.green : Color.red)
        } header: {
            Text("Space")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if info.state == "fresh", let normal = info.planKeep {
                    Text("Extracting in place needs \(Format.bytes(info.plan?.inPlaceNeeds ?? 0)); keeping the archive needs \(Format.bytes(normal.normalNeeds)).")
                }
                if plan.solidBlockBound {
                    Text("Part of this archive is one solid block, which can only be freed once all of it is extracted.")
                }
                if plan.archiveKeptWhole {
                    Text("This location cannot free space inside a file, so the archive stays whole until the end.")
                }
            }
        }
    }

    @ViewBuilder
    private func actionSection(_ info: Inspection) -> some View {
        let fresh = info.state == "fresh"
        Section {
            if fresh {
                Toggle("Keep archive", isOn: $model.keepArchive)
                    .disabled(info.inPlaceRefusal != nil)
                if (info.existing ?? 0) > 0 {
                    Picker("\(info.existing ?? 0) file(s) already exist", selection: $model.existingChoice) {
                        Text("Replace them").tag(UInt32(1))
                        Text("Keep them").tag(UInt32(2))
                    }
                }
            }
            if let notice = model.notice {
                Text(notice).font(.callout).foregroundStyle(.red)
            }
            Button {
                model.extract()
            } label: {
                Label(fresh ? "Extract" : "Resume", systemImage: "arrow.down.doc")
                    .frame(maxWidth: .infinity)
                    .font(.headline)
            }
        } footer: {
            if let why = info.inPlaceRefusal, fresh {
                Text("\(why). It can still be extracted while keeping the archive.")
            } else if fresh && !model.keepArchive {
                Text("The archive is used up as the files come out: when the extraction completes, only the extracted files are left. Keep HatchZip open until it finishes; if you leave, it pauses and can be resumed.")
            } else if fresh {
                Text("A normal extraction: the archive is not changed.")
            }
        }
    }

    private var extractingSection: some View {
        let p = model.progress
        return Section {
            switch p.phase {
            case 2:
                HStack { ProgressView(); Text("Checking volumes…").padding(.leading, 8) }
            case 3:
                ProgressView(value: Double(min(p.done, p.total)), total: Double(max(p.total, 1))) {
                    Text("Extracting…")
                }
                Text("\(Format.bytes(p.done)) of \(Format.bytes(p.total))")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.keepArchive && p.archive_len > 0 {
                    Text("Archive left: \(Format.bytes(p.archive_len))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            default:
                HStack { ProgressView(); Text("Preparing…").padding(.leading, 8) }
            }
            Button("Pause", role: .destructive) { model.pause() }
        } footer: {
            Text("Keep HatchZip open. Pausing, or leaving the app, saves progress so you can resume later.")
        }
    }

    private func finishedSection(_ r: ExtractResult) -> some View {
        Section {
            Label("Extraction complete", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            if let n = r.entries {
                row("Entries", "\(n)")
            }
            Text(r.kept == true ? "The archive was kept." : "The archive was removed.")
            if let skipped = r.skipped, skipped > 0 {
                Text("\(skipped) existing file(s) were kept instead of the archive's copies.")
            }
            if let warning = r.warning {
                Text(warning).font(.callout).foregroundStyle(.orange)
            }
            if let output = r.output {
                row("Folder", (output as NSString).lastPathComponent)
                Button("Show in Files") { openInFiles(URL(fileURLWithPath: output)) }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

struct EntriesView: View {
    let entries: [Entry]
    let total: Int

    var body: some View {
        List {
            ForEach(entries) { entry in
                HStack {
                    Image(systemName: entry.dir ? "folder" : "doc")
                        .foregroundStyle(.secondary)
                    Text(entry.path).font(.callout).lineLimit(3)
                    Spacer()
                    if !entry.dir {
                        Text(Format.bytes(entry.size)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if total > entries.count {
                Text("and \(total - entries.count) more").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Contents")
        .navigationBarTitleDisplayMode(.inline)
    }
}
