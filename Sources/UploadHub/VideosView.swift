import SwiftUI
import UniformTypeIdentifiers

struct VideosView: View {
    @Environment(AppModel.self) private var model
    @State private var editing: VideoItem?
    @State private var dropping = false

    var body: some View {
        VStack(spacing: 0) {
            VideosHeader()
                .padding(16)
            Divider()
            if model.items.isEmpty {
                EmptyGuide()
            } else {
                List {
                    ForEach(model.items) { item in
                        VideoRow(item: item) { editing = item }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
            Divider()
            LogPanel()
                .frame(height: 140)
        }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(nsColor: Darcula.ink), style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            Task {
                var urls: [URL] = []
                for provider in providers {
                    if let url = await Self.fileURL(provider) { urls.append(url) }
                }
                if !urls.isEmpty { model.add(urls) }
            }
            return true
        }
        .navigationTitle("Videos")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.chooseVideos()
                } label: {
                    Label("Videos hinzufügen", systemImage: "plus")
                }
                .help("Videos oder einen Ordner mit Videos hinzufügen (⌘O)")
                Button {
                    model.resumeAll()
                } label: {
                    Label("Alle fortsetzen", systemImage: "play.fill")
                }
                .help("Alle angehaltenen und fehlgeschlagenen Uploads fortsetzen (⇧⌘R)")
                .disabled(!model.canResumeAll)
                Button {
                    model.pauseAll()
                } label: {
                    Label("Alle anhalten", systemImage: "pause.fill")
                }
                .help("Alle Uploads anhalten (⇧⌘.)")
                .disabled(!model.canPauseAll)
            }
        }
        .sheet(item: $editing) { item in
            EditSheet(item: item)
        }
    }

    private static func fileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

struct VideosHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 10) {
            if !model.items.isEmpty {
                let done = model.items.filter { $0.state == .done }.count
                let total = model.totalBytes
                HStack(alignment: .firstTextBaseline) {
                    Text("\(done) von \(model.items.count) \(model.items.count == 1 ? "Video" : "Videos") hochgeladen")
                        .font(.title3.weight(.semibold))
                    Text("\(Fmt.size(model.uploadedBytes)) von \(Fmt.size(total))")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(statusLine)
                        .foregroundStyle(model.online ? Color.secondary : Color(nsColor: Darcula.warn))
                }
                ProgressView(value: total > 0 ? min(1, Double(model.uploadedBytes) / Double(total)) : 0)
                    .tint(Color(nsColor: Darcula.ink))
            }
            if let until = model.limitUntil {
                HStack {
                    Label("\(model.limitReason ?? "Tageslimit erreicht"). Es geht \(Fmt.moment(until)) von selbst weiter.",
                          systemImage: "hourglass")
                        .foregroundStyle(Color(nsColor: Darcula.warn))
                    Spacer()
                    Button("Jetzt versuchen") { model.tryAgainNow() }
                }
            }
            if let problem = model.loginProblem {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(nsColor: Darcula.warn))
                        .lineLimit(2)
                    Spacer()
                    Button("Zum Google-Konto") { model.pane = .account }
                }
            }
            HStack(spacing: 12) {
                if model.accounts.isEmpty {
                    Label("Noch kein Kanal angemeldet", systemImage: "person.crop.circle.badge.exclamationmark")
                        .foregroundStyle(Color(nsColor: Darcula.warn))
                    Button("Zum Google-Konto") { model.pane = .account }
                } else {
                    Text("Hochladen auf")
                    Picker("Hochladen auf", selection: $model.settings.targetChannelID) {
                        ForEach(model.accounts) { account in
                            Text(account.channelTitle).tag(Optional(account.channelID))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    .help("Kanal für die Videos, die mit „Alle hochladen“ eingereiht werden")
                }
                Spacer()
                Button("Videos hinzufügen …") { model.chooseVideos() }
                let count = model.startable.count
                Button {
                    model.startAll()
                } label: {
                    Label(count > 0 ? "Alle hochladen (\(count))" : "Alle hochladen", systemImage: "arrow.up.circle.fill")
                }
                .primaryAction()
                .disabled(count == 0 || model.targetAccount == nil || model.client == nil)
            }
            HStack(spacing: 18) {
                Toggle("Ruhezustand verhindern, solange hochgeladen wird", isOn: $model.settings.keepAwake)
                    .help("Der Mac schläft dann nicht von selbst ein. Zugeklappt im Akkubetrieb schläft er trotzdem.")
                Spacer()
                Text("\(model.settings.privacy.label) · heute \(model.uploadsToday) von 100 Uploads begonnen")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.items.contains(where: { $0.state == .done }) {
                    Button("Fertige entfernen") { model.removeDone() }
                        .controlSize(.small)
                        .help("Hochgeladene Videos aus der Liste nehmen (die Dateien bleiben)")
                }
            }
        }
    }

    private var statusLine: String {
        if !model.online { return "Keine Internetverbindung – geht weiter, sobald sie zurück ist" }
        guard model.isUploading else {
            if model.limitUntil != nil && model.items.contains(where: { $0.isActive }) { return "Wartet auf neuen YouTube-Tag" }
            return model.items.contains(where: { $0.state == .waiting }) ? "Wartet auf neuen Versuch" : ""
        }
        var parts: [String] = []
        if let speed = model.speed { parts.append(Fmt.speed(speed)) }
        if let eta = model.eta { parts.append("noch ca. \(Fmt.duration(eta))") }
        return parts.isEmpty ? "Verbindung wird aufgebaut …" : parts.joined(separator: " · ")
    }
}

struct VideoRow: View {
    @Environment(AppModel.self) private var model
    let item: VideoItem
    let edit: () -> Void
    @State private var confirmRemove = false

    var body: some View {
        let problems = model.problems(item)
        HStack(alignment: .top, spacing: 12) {
            stateIcon
                .font(.title2)
                .frame(width: 26)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.title(item))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 6) {
                    Text(item.fileName)
                    Text("·")
                    Text(Fmt.size(item.fileSize))
                    if let channel = channelName {
                        Text("·")
                        Label(channel, systemImage: "play.rectangle")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                if [.running, .queued, .paused, .waiting, .needsLogin].contains(item.state) && item.sentBytes > 0
                    || item.state == .running {
                    ProgressView(value: Double(model.sentBytes(item)), total: Double(max(item.fileSize, 1)))
                        .tint(item.state == .running ? Color(nsColor: Darcula.ink) : .secondary)
                }
                ForEach(problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: Darcula.warn))
                }
                detail
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .lineLimit(3)
            }
            Spacer(minLength: 12)
            actions
        }
        .padding(.vertical, 6)
        .contextMenu { contextMenu }
        .confirmationDialog("„\(model.title(item))“ aus der Liste entfernen?", isPresented: $confirmRemove) {
            Button("Entfernen", role: .destructive) { model.remove(item.id) }
        } message: {
            Text(item.sessionURL != nil
                 ? "Der begonnene Upload wird verworfen. Die Datei auf dem Mac bleibt, wie sie ist."
                 : "Die Datei auf dem Mac bleibt, wie sie ist.")
        }
    }

    private var channelName: String? {
        guard model.accounts.count > 1 || item.channelID != nil else { return nil }
        if let id = item.channelID { return model.account(id)?.channelTitle ?? "Kanal nicht angemeldet" }
        return nil
    }

    @ViewBuilder private var stateIcon: some View {
        switch item.state {
        case .ready: Image(systemName: "film").foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.small)
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .paused: Image(systemName: "pause.circle").foregroundStyle(.secondary)
        case .waiting: Image(systemName: "wifi.exclamationmark").foregroundStyle(Color(nsColor: Darcula.warn))
        case .needsLogin:
            Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(Color(nsColor: Darcula.warn))
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color(nsColor: Darcula.danger))
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: Darcula.success))
        }
    }

    private var amount: String {
        "\(Fmt.size(model.sentBytes(item))) von \(Fmt.size(item.fileSize))"
    }

    @ViewBuilder private var detail: some View {
        switch item.state {
        case .ready:
            Text(firstLine(model.description(item)))
        case .running:
            let rate = model.speed.map { " · \(Fmt.speed($0))" } ?? ""
            let rest: String = {
                guard let speed = model.speed, speed > 0 else { return "" }
                return " · noch ca. \(Fmt.duration(Double(item.fileSize - model.sentBytes(item)) / speed))"
            }()
            Text(amount + rate + rest)
        case .queued:
            Text(model.limitUntil != nil ? "Wartet auf neuen YouTube-Tag · \(amount)" : "Wartet · \(amount)")
        case .paused:
            Text("Angehalten · \(amount)")
        case .waiting:
            if !model.online {
                Text("\(item.message ?? "Unterbrochen") · \(amount) · geht weiter, sobald das Internet zurück ist")
            } else if let date = model.retryAt[item.id], date > Date() {
                Text("\(item.message ?? "Unterbrochen") · \(amount) · neuer Versuch in \(Text(date, style: .timer))")
            } else {
                Text("\(item.message ?? "Unterbrochen") · \(amount) · neuer Versuch gleich")
            }
        case .needsLogin, .failed:
            Text("\(item.message ?? "Fehler") · \(amount)")
        case .done:
            let finished = item.finishedAt.map { "fertig \(Fmt.moment($0))" } ?? "fertig"
            Text("\(finished) · \(model.settings.privacy == .private ? "in YouTube Studio" : "auf YouTube")"
                 + (item.videoID.map { " · ID \($0)" } ?? ""))
        }
    }

    private var detailColor: Color {
        switch item.state {
        case .needsLogin, .waiting: return Color(nsColor: Darcula.warn)
        case .failed: return Color(nsColor: Darcula.danger)
        default: return .secondary
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 4) {
            if item.isEditable && item.state != .running {
                iconButton("pencil.circle", "Titel und Beschreibung bearbeiten", action: edit)
            }
            switch item.state {
            case .running, .queued, .waiting:
                iconButton("pause.circle", "Anhalten") { model.pause(item.id) }
            case .ready, .paused:
                iconButton("arrow.up.circle", "Dieses Video hochladen") { model.start(item.id) }
                    .disabled(!model.problems(item).isEmpty || (item.channelID == nil && model.targetAccount == nil))
            case .needsLogin, .failed:
                iconButton("arrow.clockwise.circle", "Erneut versuchen") { model.start(item.id) }
            case .done:
                iconButton("play.rectangle", "In YouTube Studio öffnen") { model.openOnYouTube(item) }
            }
            iconButton("magnifyingglass.circle", "Im Finder zeigen") { model.reveal(item) }
            iconButton("xmark.circle", "Aus der Liste entfernen …") { confirmRemove = true }
                .disabled(item.state == .running)
        }
        .font(.title2)
    }

    @ViewBuilder private var contextMenu: some View {
        if item.isEditable && item.state != .running {
            Button("Titel und Beschreibung bearbeiten …", action: edit)
        }
        if item.sessionURL == nil && item.state != .done && item.state != .running && model.accounts.count > 1 {
            Menu("Auf Kanal hochladen") {
                ForEach(model.accounts) { account in
                    Button {
                        model.setChannel(item.id, channelID: account.channelID)
                    } label: {
                        if item.channelID == account.channelID {
                            Label(account.channelTitle, systemImage: "checkmark")
                        } else {
                            Text(account.channelTitle)
                        }
                    }
                }
            }
        }
        if item.state == .done {
            Button("In YouTube Studio öffnen") { model.openOnYouTube(item) }
        }
        Button("Im Finder zeigen") { model.reveal(item) }
        Divider()
        Button("Aus der Liste entfernen …") { confirmRemove = true }
            .disabled(item.state == .running)
    }

    private func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "Ohne Beschreibung" : line
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
        }
        .buttonStyle(.borderless)
        .help(help)
    }
}

/// Own title and description for one video.
struct EditSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let item: VideoItem
    @State private var title = ""
    @State private var description = ""

    var body: some View {
        let problems = Metadata.titleProblems(title) + Metadata.descriptionProblems(description)
        VStack(alignment: .leading, spacing: 12) {
            Text(item.fileName).font(.headline).lineLimit(1).truncationMode(.middle)
            Text("Titel").foregroundStyle(.secondary)
            TextField("Titel", text: $title)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Text("\(title.precomposedStringWithCanonicalMapping.count) von \(Metadata.titleLimit) Zeichen")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Text("Beschreibung").foregroundStyle(.secondary)
            TextEditor(text: $description)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 180)
                .background(Color(nsColor: Darcula.background), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: Darcula.border)))
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: Darcula.warn))
            }
            HStack {
                Button("Vorlage verwenden") {
                    title = model.templateTitle(item.fileName)
                    description = Metadata.description(template: model.settings.descriptionTemplate, title: title,
                                                       fileName: item.fileName)
                }
                .help("Titel aus dem Dateinamen und Beschreibung aus der Vorlage")
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Übernehmen") {
                    model.setMetadata(item.id, title: title.precomposedStringWithCanonicalMapping,
                                      description: description.precomposedStringWithCanonicalMapping)
                    dismiss()
                }
                .primaryAction()
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            title = model.title(item)
            description = model.description(item)
        }
    }
}

/// Shown until the first video is added.
struct EmptyGuide: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("So kommen deine Videos auf YouTube")
                    .font(.title2.weight(.semibold))
                StepRow(number: 1, title: "Google-Konto verbinden", done: !model.accounts.isEmpty) {
                    Text("Client-Datei einlesen und jeden Kanal anmelden, auf den hochgeladen werden soll.")
                        .foregroundStyle(.secondary)
                }
                StepRow(number: 2, title: "Vorlage prüfen", done: false) {
                    Text("Der Titel kommt aus dem Dateinamen, die Beschreibung aus deiner Vorlage, z. B. mit Copyright-Hinweis. "
                         + "Sichtbarkeit „Privat“ ist wie ein Entwurf.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                StepRow(number: 3, title: "Videos hinzufügen", done: false) {
                    Text("Einen Ordner oder Dateien wählen, oder hierher ziehen. Jedes Video lässt sich vor dem Start einzeln "
                         + "anpassen.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                StepRow(number: 4, title: "Alle hochladen", done: false) {
                    Text("Kanal wählen und starten. UploadHub lädt ein Video nach dem anderen und macht nach Abbrüchen, "
                         + "Neustarts und dem Tageslimit von selbst an derselben Stelle weiter.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    Button("Videos hinzufügen …") { model.chooseVideos() }
                        .primaryAction()
                        .controlSize(.large)
                    if model.accounts.isEmpty {
                        Button("Zum Google-Konto") { model.pane = .account }
                            .controlSize(.large)
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}
