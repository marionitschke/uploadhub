import SwiftUI

/// „Kanal-Videos“: private videos already on a channel, with the title and description the template
/// would give them.
struct ChannelVideosView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmApply = false

    var body: some View {
        let editor = model.editor
        VStack(spacing: 0) {
            ChannelVideosHeader(confirmApply: $confirmApply)
                .padding(16)
            Divider()
            if editor.loadedAt == nil {
                guide
            } else if editor.listed.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 40))
                        .foregroundStyle(Color(nsColor: Darcula.success))
                    Text(editor.videos.isEmpty ? "Auf diesem Kanal gibt es keine privaten Videos."
                         : "Titel und Beschreibung aller \(editor.videos.count) privaten Videos passen zur Vorlage.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(editor.listed) { video in
                        ChannelVideoRow(video: video)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
            Divider()
            LogPanel()
                .frame(height: 140)
        }
        .navigationTitle("Kanal-Videos")
        .onAppear {
            if editor.account == nil {
                editor.channelID = model.settings.targetChannelID ?? model.accounts.first?.channelID
            }
        }
        .confirmationDialog(confirmTitle, isPresented: $confirmApply) {
            Button("Ändern") { editor.apply() }
        } message: {
            Text("Titel und Beschreibung werden bei YouTube überschrieben. Die bisherigen Texte sichert UploadHub "
                 + "vorher in eine Datei, zurückändern geht aber nur von Hand. Tags, Kategorie und Sichtbarkeit "
                 + "bleiben, wie sie sind.")
        }
    }

    private var confirmTitle: String {
        let count = model.editor.selected.count
        let channel = model.editor.account?.channelTitle ?? "dem Kanal"
        return "\(count) \(count == 1 ? "Video" : "Videos") auf „\(channel)“ ändern?"
    }

    /// In a ScrollView like the other guides: the wrapped text's height must not size the window.
    private var guide: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
            Text("Titel und Beschreibung nachträglich anpassen").font(.title3.weight(.semibold))
            Text("UploadHub lädt die privaten Videos des Kanals – auch Entwürfe aus YouTube Studio – und zeigt, wie "
                 + "Titel und Beschreibung nach der Vorlage aussehen würden. Geändert wird erst nach „Ändern“, und "
                 + "nur die angehakten Videos.")
            VStack(alignment: .leading, spacing: 6) {
                bullet("Titel: der bisherige Titel mit den Regeln der Vorlage (Unterstriche, „Aus dem Titel entfernen“, "
                       + "Datum, Bandname).")
                bullet("Beschreibung: neu aus der Vorlage. Die bisherige Beschreibung wird ersetzt.")
                bullet("Tags, Kategorie, Sprache und Sichtbarkeit bleiben unverändert; ein Entwurf bleibt ein Entwurf.")
                bullet("Laden kostet fast nichts. Jede Änderung kostet \(ChannelEditor.unitsPerChange) von 10.000 "
                       + "Einheiten pro Tag, also knapp \(ChannelEditor.changesPerDay) Videos pro Tag; das Kontingent "
                       + "für Uploads ist davon getrennt.")
            }
            .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(width: 600, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•")
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ChannelVideosHeader: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmApply: Bool

    var body: some View {
        let editor = model.editor
        @Bindable var bindable = editor
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if model.accounts.isEmpty {
                    Label("Noch kein Kanal angemeldet", systemImage: "person.crop.circle.badge.exclamationmark")
                        .foregroundStyle(Color(nsColor: Darcula.warn))
                    Button("Zum Google-Konto") { model.pane = .account }
                } else {
                    Text("Kanal")
                    Picker("Kanal", selection: $bindable.channelID) {
                        ForEach(model.accounts) { account in
                            Text(account.channelTitle).tag(Optional(account.channelID))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    .disabled(editor.busy)
                    Button(editor.loadedAt == nil ? "Private Videos laden" : "Neu laden") { editor.load() }
                        .disabled(editor.busy || editor.account == nil || model.client == nil)
                    if editor.loading {
                        progressIndicator
                        Text("Wird geladen …").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if editor.applying {
                    if let progress = editor.progress {
                        Text("\(progress.done) von \(progress.total)").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Button("Anhalten") { editor.stop() }
                } else if editor.loadedAt != nil {
                    let count = editor.selected.count
                    Button {
                        confirmApply = true
                    } label: {
                        Label(count > 0 ? "Ändern (\(count))" : "Ändern", systemImage: "square.and.pencil")
                    }
                    .primaryAction()
                    .disabled(count == 0 || !editor.canEdit || editor.busy)
                    .help(editor.canEdit ? "Titel und Beschreibung der angehakten Videos bei YouTube ändern"
                          : "Dafür fehlt die Berechtigung „YouTube-Konto verwalten“")
                }
            }
            if let progress = editor.progress {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                    .tint(Color(nsColor: Darcula.ink))
            }
            if editor.account != nil && !editor.canEdit {
                HStack {
                    Label("Zum Ändern braucht UploadHub zusätzlich die Berechtigung „YouTube-Konto verwalten“. Den Kanal "
                          + "einmal neu anmelden und auf Googles Seite alle Häkchen setzen; laufende Uploads gehen weiter.",
                          systemImage: "lock.fill")
                        .foregroundStyle(Color(nsColor: Darcula.warn))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer()
                    Button("Neu anmelden") { model.signIn() }
                        .disabled(model.signingIn || model.client == nil)
                }
            }
            if let problem = editor.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: Darcula.warn))
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if editor.loadedAt != nil {
                HStack(spacing: 14) {
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !editor.listed.isEmpty && !editor.busy {
                        Button("Alle anhaken") { editor.selectAll(true) }.controlSize(.small)
                        Button("Keine") { editor.selectAll(false) }.controlSize(.small)
                    }
                    Button("Sicherungen …") { editor.openBackups() }
                        .controlSize(.small)
                        .help("Ordner mit den bisherigen Titeln und Beschreibungen vor jeder Änderung")
                }
            }
        }
    }

    private var summary: String {
        let editor = model.editor
        var parts = ["\(editor.videos.count) private Videos", "\(editor.fitting) passen schon"]
        if editor.others > 0 { parts.append("\(editor.others) öffentliche oder nicht gelistete nicht angezeigt") }
        let today = editor.changesToday.today()
        if today > 0 { parts.append("heute \(today) geändert (\(today * ChannelEditor.unitsPerChange) Einheiten)") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var progressIndicator: some View {
        #if SNAPSHOT
        Image(systemName: "hourglass").foregroundStyle(.secondary)
        #else
        ProgressView().controlSize(.small)
        #endif
    }
}

private struct ChannelVideoRow: View {
    @Environment(AppModel.self) private var model
    let video: RemoteVideo
    @State private var showDescription = false

    var body: some View {
        let editor = model.editor
        let proposal = editor.proposal(video)
        let outcome = editor.outcomes[video.id]
        let problems = outcome == .done ? [] : editor.problems(video)
        HStack(alignment: .top, spacing: 12) {
            leading(outcome: outcome, problems: problems)
                .frame(width: 26)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                if outcome == .done {
                    Text(video.title).font(.headline).lineLimit(1)
                } else {
                    Text(proposal.title).font(.headline).lineLimit(1)
                    if proposal.title != video.title {
                        Text("bisher: \(video.title)")
                            .strikethrough()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: 6) {
                    if let fileName = video.fileName { Text(fileName) ; Text("·") }
                    if let published = video.published { Text("hochgeladen \(Fmt.moment(published))") ; Text("·") }
                    Text("ID \(video.id)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                if outcome != .done && proposal.description != video.description {
                    DisclosureGroup(isExpanded: $showDescription) {
                        HStack(alignment: .top, spacing: 12) {
                            descriptionBox("Bisher", video.description.isEmpty ? "(leer)" : video.description)
                            descriptionBox("Neu", proposal.description)
                        }
                        .padding(.top, 4)
                    } label: {
                        Text("Beschreibung wird ersetzt").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: Darcula.warn))
                }
                switch outcome {
                case .done:
                    Text("Geändert").font(.caption).foregroundStyle(Color(nsColor: Darcula.success))
                case .failed(let text):
                    Text(text).font(.caption).foregroundStyle(Color(nsColor: Darcula.danger)).lineLimit(3)
                case .working, nil:
                    EmptyView()
                }
            }
            Spacer(minLength: 12)
            Button {
                editor.openInStudio(video)
            } label: {
                Image(systemName: "play.rectangle")
            }
            .buttonStyle(.borderless)
            .font(.title2)
            .help("In YouTube Studio öffnen")
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private func leading(outcome: ChannelEditor.Outcome?, problems: [String]) -> some View {
        let editor = model.editor
        switch outcome {
        case .working:
            #if SNAPSHOT
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(Color(nsColor: Darcula.ink)).font(.title2)
            #else
            ProgressView().controlSize(.small)
            #endif
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: Darcula.success)).font(.title2)
        case .failed, nil:
            Toggle("", isOn: Binding(get: { editor.isSelected(video) },
                                     set: { editor.setSelected(video, $0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!problems.isEmpty || editor.busy)
                .help(problems.isEmpty ? "Dieses Video ändern" : "YouTube würde diesen Titel oder diese Beschreibung ablehnen")
        }
    }

    private func descriptionBox(_ heading: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: Darcula.background), in: RoundedRectangle(cornerRadius: 6))
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
