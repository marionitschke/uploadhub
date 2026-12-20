import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.pane) {
                ForEach(Pane.allCases) { pane in
                    PaneRow(pane: pane, selected: model.pane == pane)
                        .tag(pane)
                        .listRowBackground(DarculaRowBackground(selected: model.pane == pane))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(nsColor: Darcula.surface))
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            switch model.pane ?? .videos {
            case .account: AccountView()
            case .template: TemplateView()
            case .videos: VideosView()
            case .channel: ChannelVideosView()
            }
        }
        .overlay(alignment: .bottom) {
            if let banner = model.banner {
                Text(banner.text)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(nsColor: Darcula.raised), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: Darcula.border)))
                    .padding(.bottom, 24)
                    .transition(.opacity)
                    .id(banner.id)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.banner)
        .alert(model.notice?.title ?? "", isPresented: Binding(
            get: { model.notice != nil },
            set: { if !$0 { model.notice = nil } }
        ), presenting: model.notice) { _ in
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }
}

/// Sidebar row with status, as in TakeoutHub.
struct PaneRow: View {
    @Environment(AppModel.self) private var model
    let pane: Pane
    /// On the selection color: white text, and white symbols unless their status color still reads.
    var selected = false

    var body: some View {
        let info = status
        HStack(spacing: 10) {
            Group {
                if info.busy {
                    #if SNAPSHOT
                    // ImageRenderer draws a placeholder instead of a spinner.
                    Image(systemName: info.symbol).foregroundStyle(symbolStyle(info.color))
                    #else
                    ProgressView().controlSize(.small)
                    #endif
                } else {
                    Image(systemName: info.symbol).foregroundStyle(symbolStyle(info.color))
                }
            }
            .font(.title2)
            .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(info.title)
                    .font(.headline)
                    .foregroundStyle(selected ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
                Text(info.text)
                    .font(.caption)
                    .foregroundStyle(selected ? AnyShapeStyle(Color.white.opacity(0.75)) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    /// Warning and success keep at least 3:1 on the selection; ink, danger and grey turn white.
    private func symbolStyle(_ color: NSColor?) -> AnyShapeStyle {
        guard let color else { return selected ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary) }
        if selected && color != Darcula.warn && color != Darcula.success { return AnyShapeStyle(Color.white) }
        return AnyShapeStyle(Color(nsColor: color))
    }

    /// `color` nil: the secondary text color.
    private var status: (title: String, text: String, symbol: String, color: NSColor?, busy: Bool) {
        switch pane {
        case .account:
            if model.signingIn { return ("Google-Konto", "Anmeldung im Browser …", "person.crop.circle", Darcula.ink, true) }
            if model.client == nil {
                return ("Google-Konto", "Client-Datei einlesen", "person.crop.circle.badge.exclamationmark", Darcula.warn, false)
            }
            if model.loginProblem != nil {
                return ("Google-Konto", "Neu anmelden nötig", "person.crop.circle.badge.exclamationmark", Darcula.warn, false)
            }
            if model.accounts.isEmpty {
                return ("Google-Konto", "Mit YouTube verbinden", "person.crop.circle.badge.plus", Darcula.warn, false)
            }
            let names = model.accounts.map(\.channelTitle).joined(separator: ", ")
            return ("Google-Konto", names, "person.crop.circle.fill", Darcula.success, false)
        case .template:
            let problems = Metadata.descriptionProblems(
                Metadata.description(template: model.settings.descriptionTemplate, title: "Titel", fileName: "Titel.mp4"))
                + Metadata.tagProblems(model.tags)
            if !problems.isEmpty { return ("Vorlage", problems[0], "exclamationmark.triangle.fill", Darcula.warn, false) }
            return ("Vorlage", "\(model.settings.privacy.label) · Titel aus Dateiname", "text.badge.checkmark", nil, false)
        case .videos:
            let items = model.items
            if items.isEmpty { return ("Videos", "Noch keine Videos", "film.stack", nil, false) }
            let done = items.filter { $0.state == .done }.count
            let counter = "\(done) von \(items.count) hochgeladen"
            if items.contains(where: { $0.state == .needsLogin }) {
                return ("Videos", "Anmeldung nötig · \(counter)", "exclamationmark.triangle.fill", Darcula.warn, false)
            }
            if items.contains(where: { $0.state == .failed }) {
                return ("Videos", "Fehler · \(counter)", "xmark.octagon.fill", Darcula.danger, false)
            }
            if model.isUploading {
                let rate = model.speed.map { " · \(Fmt.speed($0))" } ?? ""
                return ("Videos", counter + rate, "arrow.up.circle", Darcula.ink, true)
            }
            if let until = model.limitUntil, items.contains(where: { $0.isActive }) {
                return ("Videos", "Tageslimit · weiter \(Fmt.moment(until))", "hourglass", Darcula.warn, false)
            }
            if items.contains(where: { $0.state == .waiting }) {
                return ("Videos", (model.online ? "Wartet auf neuen Versuch" : "Keine Internetverbindung") + " · \(counter)",
                        "wifi.exclamationmark", Darcula.warn, false)
            }
            if done == items.count { return ("Videos", "Alle \(done) hochgeladen", "checkmark.circle.fill", Darcula.success, false) }
            return ("Videos", counter, "film.stack", nil, false)
        case .channel:
            let editor = model.editor
            let symbol = "rectangle.and.pencil.and.ellipsis"
            if editor.loading { return ("Kanal-Videos", "Wird geladen …", symbol, Darcula.ink, true) }
            if let progress = editor.progress {
                return ("Kanal-Videos", "Ändert \(progress.done) von \(progress.total) …", symbol, Darcula.ink, true)
            }
            if editor.problem != nil { return ("Kanal-Videos", "Angehalten", "exclamationmark.triangle.fill", Darcula.warn, false) }
            guard editor.loadedAt != nil else { return ("Kanal-Videos", "Titel und Beschreibung anpassen", symbol, nil, false) }
            let open = editor.selected.count
            if open > 0 { return ("Kanal-Videos", "\(open) \(open == 1 ? "Änderung" : "Änderungen") vorgeschlagen", symbol, Darcula.ink, false) }
            return ("Kanal-Videos", "Alle \(editor.videos.count) privaten Videos passen", "checkmark.circle.fill", Darcula.success, false)
        }
    }
}

/// A numbered step with title and text, as in TakeoutHub's guide.
struct StepRow<Content: View>: View {
    let number: Int
    let title: String
    var done = false
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if done {
                    Image(systemName: "checkmark").font(.headline.weight(.bold))
                } else {
                    Text("\(number)").font(.headline)
                }
            }
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(Color(nsColor: done ? Darcula.success.blended(withFraction: 0.25, of: .black)! : Darcula.main),
                        in: Circle())
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct LogPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Protokoll").font(.headline)
                Spacer()
                Button("Öffnen") { model.openLog() }
                    .controlSize(.small)
                    .help(Fmt.path(AppPaths.logFile))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.logLines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(line.contains("WARNUNG") ? Color(nsColor: Darcula.warn) : Color.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(8)
                }
                .background(Color(nsColor: Darcula.surface), in: RoundedRectangle(cornerRadius: 6))
                .onAppear { proxy.scrollTo(model.logLines.count - 1, anchor: .bottom) }
                .onChange(of: model.logLines.count) { _, count in proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
