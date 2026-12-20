// Test harness for Tests/run.sh: runs the real AppModel against Tests/youtube_mock.py.
// Only runs with UPLOADHUB_HOME and UPLOADHUB_GOOGLE (own state, own log, tokens in a file, no Google).
//
//   UploadTest <scenario> [videos folder]
//     metadata      → title and description rules
//     client        → reading client files
//     login         → signs in Kanal A, then Kanal B
//     scope         → sign-in without the upload permission must fail
//     full          → signs in, adds the folder, uploads everything to Kanal A
//     channels      → first video to Kanal A, the rest to Kanal B
//     quit          → quits in the middle of the first upload
//     resume        → continues after a restart (same UPLOADHUB_HOME)
//     relogin       → the sign-in expires during the upload
//     quota         → Google reports the daily limit
//     problems      → videos with impossible titles stay in the list
//     broken        → an unreadable state.json is set aside
//     edit          → „Kanal-Videos“: loads drafts, proposes texts, changes the ticked ones, keeps a backup
//     editperm      → without „YouTube-Konto verwalten“ loading works, changing stops at once
//     editquota     → the API quota runs out after one change; without file names in the list
import AppKit
import CryptoKit
import Foundation

@MainActor
func wait(timeout: Double, until condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while !condition() && Date() < end {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    return condition()
}

func check(_ ok: Bool, _ text: String) -> Bool {
    print("\(ok ? "ok" : "FEHLER"): \(text)")
    return ok
}

/// The "browser": requests Google's page, which redirects to the app's loopback listener.
var nextChannel = "UC_A"
@MainActor
func installBrowser() {
    GoogleAuth.openBrowser = { url in
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "test_channel", value: nextChannel)]
        URLSession.shared.dataTask(with: components.url!) { _, _, error in
            if let error { print("Browser: \(error.localizedDescription)") }
        }.resume()
    }
}

@MainActor
func writeClient(_ json: String) -> URL {
    let url = AppPaths.testHome!.appendingPathComponent("client_secret_test.json")
    try? FileManager.default.createDirectory(at: AppPaths.testHome!, withIntermediateDirectories: true)
    try? json.write(to: url, atomically: true, encoding: .utf8)
    return url
}

let validClient = """
    {"installed":{"client_id":"test-client.apps.googleusercontent.com","project_id":"test-projekt",
    "auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token",
    "client_secret":"test-geheim","redirect_uris":["http://localhost"]}}
    """

@MainActor
func signIn(_ model: AppModel, channel: String) -> Bool {
    nextChannel = channel
    let before = model.accounts.count
    model.signIn()
    let done = wait(timeout: 20) { !model.signingIn && model.notice == nil && model.accounts.count > before }
    if !done { print("Anmeldung: \(model.notice?.message ?? "Zeitüberschreitung")") }
    return done
}

@MainActor
func setUp(_ model: AppModel, folder: String?) -> Bool {
    model.importClient(from: writeClient(validClient))
    guard model.client != nil, signIn(model, channel: "UC_A") else { return false }
    if let folder { model.add([URL(fileURLWithPath: folder)]) }
    model.settings.descriptionTemplate = "{titel}\n\n© {jahr} Testkanal. Alle Rechte vorbehalten.\nDatei: {dateiname}"
    model.settings.tags = "Test, Stadthalle Konzert"
    model.settings.removeFromTitle = "+KAMERA video+"
    // The upload checks (check_videos.py) only know underscores and removal; Kanal-Videos turns these on.
    model.settings.expandDates = false
    model.settings.bandUppercase = false
    return true
}

@MainActor
func finished(_ model: AppModel) -> Bool {
    !model.items.contains { $0.isActive }
}

@MainActor
func summary(_ model: AppModel) {
    for item in model.items {
        print("  \(item.fileName): \(item.state.rawValue), \(item.sentBytes)/\(item.fileSize), "
              + "Kanal \(item.channelID ?? "-"), ID \(item.videoID ?? "-")\(item.message.map { ", \($0)" } ?? "")")
    }
}

@MainActor
func run() -> Int32 {
    let arguments = CommandLine.arguments
    guard AppPaths.isTest, Endpoints.testBase != nil, arguments.count >= 2 else {
        print("Nur mit UPLOADHUB_HOME, UPLOADHUB_GOOGLE und <szenario> aufrufen")
        return 2
    }
    let scenario = arguments[1]
    let folder = arguments.count > 2 ? arguments[2] : nil
    installBrowser()

    switch scenario {
    case "metadata":
        var ok = true
        let nfd = "Müller_Konzert__2019 .mp4".decomposedStringWithCanonicalMapping
        ok = check(Metadata.title(fileName: nfd, rules: .init(underscores: true)) == "Müller Konzert 2019", "Titel aus NFD-Namen mit _") && ok
        ok = check(Metadata.title(fileName: nfd, rules: .init(underscores: true)).unicodeScalars.count == 19, "Titel ist NFC") && ok
        ok = check(Metadata.title(fileName: "2019-05-12_Fest.mov", rules: .init(underscores: false)) == "2019-05-12_Fest", "ohne _-Ersatz") && ok
        let tagged = Metadata.TitleRules(underscores: true, removing: ["+kamera video+"])
        ok = check(Metadata.title(fileName: "Probe - Gitarrensolo +kamera video+.mp4", rules: tagged)
                   == "Probe - Gitarrensolo", "Text am Ende entfernt") && ok
        ok = check(Metadata.title(fileName: "Konzert +Kamera Video+ Teil 2.mp4", rules: tagged)
                   == "Konzert Teil 2", "Text in der Mitte, andere Schreibweise") && ok
        ok = check(Metadata.title(fileName: "Konzert_-_+kamera_video+.mp4", rules: tagged)
                   == "Konzert", "übrig gebliebener Bindestrich fällt weg") && ok
        ok = check(Metadata.title(fileName: "Teil 1 -.mp4", rules: tagged) == "Teil 1 -",
                   "ohne Treffer bleibt der Titel unverändert") && ok
        ok = check(Metadata.title(fileName: "+kamera video+.mp4", rules: tagged) == ""
                   && !Metadata.titleProblems("").isEmpty, "nichts übrig → leerer Titel wird markiert") && ok
        ok = check(Metadata.removals(" +kamera video+ , (HD),, ") == ["+kamera video+", "(HD)"], "Liste der Texte") && ok
        // Date and band name, with titles as they are on the channel and file names of the queue.
        var dated = tagged
        dated.dates = true
        dated.bandUppercase = true
        let cases: [(String, String, String)] = [
            ("Abendrot 02 04 05 Kulturhaus in Görlitz +kamera video+", "ABENDROT 02.04.2005 Kulturhaus in Görlitz",
             "drei Zahlen"),
            ("Blaue Stunde 17 10 2004 Holzhalle in Niesky", "BLAUE STUNDE 17.10.2004 Holzhalle in Niesky", "vierstelliges Jahr"),
            ("Funkenflug 10.04.04 Kesselhaus in Chemnitz +kamera video+", "FUNKENFLUG 10.04.2004 Kesselhaus in Chemnitz", "mit Punkten"),
            ("Graufeld 30.10.2004 Herbst-Fest in Zittau", "GRAUFELD 30.10.2004 Herbst-Fest in Zittau",
             "schon ausgeschrieben"),
            ("Sturmglas am 03.05.04 Cafe Mitte in Jena", "STURMGLAS am 03.05.2004 Cafe Mitte in Jena", "„am“ bleibt klein"),
            ("Eis am 21 02 04 in Dresden dv", "EIS am 21.02.2004 in Dresden dv", "„am“ vor drei Zahlen"),
            ("Nachtzug '29 18 12 05 Klubhaus in Berlin", "NACHTZUG '29 18.12.2005 Klubhaus in Berlin", "'29 gehört zum Namen"),
            ("Kapelle 7 29 09 07 Jugendhaus in Zittau", "KAPELLE 7 29.09.2007 Jugendhaus in Zittau", "Zahl im Bandnamen"),
            ("Kapelle 7 01 05 04 Jugendhaus", "KAPELLE 7 01.05.2004 Jugendhaus", "vierte Zahl verschiebt das Datum"),
            ("Großstadt 18.02.05  Halle in Dresden", "GROSSSTADT 18.02.2005 Halle in Dresden", "ß, doppeltes Leerzeichen"),
            ("Mühlstein 1.5.04 Sommer-Fest", "MÜHLSTEIN 01.05.2004 Sommer-Fest", "einstellig, Umlaut"),
            ("Rost 1999 Stadthalle in Görlitz", "ROST 1999 Stadthalle in Görlitz", "nur Jahreszahl"),
            ("Abendrot - \"Letzter Sommer\" - 2004 - Prag", "ABENDROT - \"Letzter Sommer\" - 2004 - Prag",
             "Bindestrich beendet den Bandnamen"),
            ("Tiefdruck 24.07.04 Sommer-Fest 2004 in Pilsen", "TIEFDRUCK 24.07.2004 Sommer-Fest 2004 in Pilsen",
             "erstes Datum zählt"),
            ("Konzert 31 02 05 Halle", "Konzert 31 02 05 Halle", "kein gültiges Datum"),
            ("Club 007 in Prag", "Club 007 in Prag", "ohne Datum unverändert"),
            ("Konzert 02 04 98", "KONZERT 02.04.1998", "98 → 1998"),
            ("Wellenbrecher 17.10.03 Klubhaus in Zittau_zugabe +kamera video+", "WELLENBRECHER 17.10.2003 Klubhaus in Zittau zugabe",
             "mit Unterstrich"),
        ]
        for (input, expected, label) in cases {
            let result = Metadata.title(base: input, rules: dated)
            ok = check(result == expected, "\(label): „\(result)“") && ok
            ok = check(Metadata.title(base: result, rules: dated) == result, "\(label): zweimal angewendet gleich") && ok
        }
        var onlyDate = dated
        onlyDate.bandUppercase = false
        ok = check(Metadata.title(base: "Abendrot 02 04 05 Stadthalle", rules: onlyDate) == "Abendrot 02.04.2005 Stadthalle",
                   "nur Datum") && ok
        var onlyBand = dated
        onlyBand.dates = false
        ok = check(Metadata.title(base: "Abendrot 02 04 05 Stadthalle", rules: onlyBand) == "ABENDROT 02 04 05 Stadthalle",
                   "nur Bandname") && ok
        let old = try? JSONDecoder().decode(Settings.self, from: Data("{}".utf8))
        ok = check(old?.expandDates == true && old?.bandUppercase == true, "ältere Einstellungen: beide Regeln an") && ok
        let model = AppModel.shared
        model.settings.removeFromTitle = "+kamera video+"
        ok = check(model.templateTitle("Blaue Stunde am 01.05.04 in Prag +kamera video+.mp4")
                   == "BLAUE STUNDE am 01.05.2004 in Prag", "Titel aus der Vorlage für Uploads") && ok
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        let text = Metadata.description(template: "{titel}\n© {jahr} X\n{dateiname}\n", title: "T", fileName: "a_b.mp4")
        ok = check(text == "T\n© \(year) X\na_b.mp4", "Platzhalter ersetzt, Rand entfernt") && ok
        ok = check(Metadata.titleProblems(String(repeating: "a", count: 100)).isEmpty, "100 Zeichen erlaubt") && ok
        ok = check(Metadata.titleProblems(String(repeating: "ä", count: 101)).count == 1, "101 Zeichen zu lang") && ok
        ok = check(Metadata.titleProblems("a <b>").count == 1, "< im Titel") && ok
        ok = check(Metadata.descriptionProblems(String(repeating: "ü", count: 2501)).count == 1, "5002 Bytes zu lang") && ok
        ok = check(Metadata.descriptionProblems(String(repeating: "ü", count: 2500)).isEmpty, "5000 Bytes erlaubt") && ok
        ok = check(Metadata.tags(" a, b c ,, d ") == ["a", "b c", "d"], "Tags getrennt") && ok
        ok = check(Upload.confirmedBytes("bytes=0-524287") == 524288 && Upload.confirmedBytes(nil) == 0, "Range gelesen") && ok
        let reset = QuotaCounter.nextReset(after: Date())
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = QuotaCounter.pacific
        let parts = pacific.dateComponents([.hour, .minute], from: reset)
        ok = check(parts.hour == 0 && parts.minute == 0 && reset > Date() && reset.timeIntervalSinceNow <= 86400,
                   "Kontingent-Tag endet um Mitternacht Pazifikzeit") && ok
        return ok ? 0 : 1

    case "client":
        let model = AppModel.shared
        var ok = true
        model.importClient(from: writeClient(#"{"web":{"client_id":"x","client_secret":"y"}}"#))
        ok = check(model.client == nil && (model.notice?.message.contains("Webanwendung") ?? false), "Web-Client abgelehnt") && ok
        model.notice = nil
        model.importClient(from: writeClient("kein json"))
        ok = check(model.client == nil && model.notice != nil, "Unsinn abgelehnt") && ok
        model.notice = nil
        model.importClient(from: writeClient(validClient))
        ok = check(model.client?.clientID == "test-client.apps.googleusercontent.com", "Desktop-Client eingelesen") && ok
        let mode = (try? FileManager.default.attributesOfItem(atPath: AppPaths.clientFile.path)[.posixPermissions] as? Int) ?? 0
        ok = check(mode == 0o600, "Kopie nur für den Nutzer lesbar") && ok
        let log = (try? String(contentsOf: AppPaths.logFile, encoding: .utf8)) ?? ""
        ok = check(!log.contains("test-geheim"), "Clientschlüssel nicht im Protokoll") && ok
        return ok ? 0 : 1

    case "login":
        let model = AppModel.shared
        model.importClient(from: writeClient(validClient))
        var ok = check(signIn(model, channel: "UC_A"), "Kanal A angemeldet")
        ok = check(model.accounts.map(\.channelTitle) == ["Kanal A"] && model.settings.targetChannelID == "UC_A",
                   "Kanal A ist Ziel") && ok
        ok = check(signIn(model, channel: "UC_B"), "Kanal B angemeldet") && ok
        ok = check(model.accounts.map(\.channelTitle) == ["Kanal A", "Kanal B"] && model.settings.targetChannelID == "UC_A",
                   "zwei Kanäle, Ziel bleibt A") && ok
        let tokens = (try? TokenStore.all()) ?? [:]
        ok = check(Set(tokens.keys) == ["UC_A", "UC_B"], "zwei Refresh-Tokens gespeichert") && ok
        let log = (try? String(contentsOf: AppPaths.logFile, encoding: .utf8)) ?? ""
        ok = check(!tokens.values.contains { log.contains($0) } && !log.contains("at-"), "keine Tokens im Protokoll") && ok
        return ok ? 0 : 1

    case "scope":
        let model = AppModel.shared
        model.importClient(from: writeClient(validClient))
        model.signIn()
        _ = wait(timeout: 20) { !model.signingIn }
        print("Hinweis: \(model.notice?.message ?? "-")")
        return check(model.accounts.isEmpty && (model.notice?.message.contains("Videos hochladen") ?? false),
                     "ohne Upload-Recht abgelehnt") ? 0 : 1

    case "full", "quota", "relogin":
        let model = AppModel.shared
        guard setUp(model, folder: folder) else { return 1 }
        let count = model.items.count
        model.startAll()
        let ended = wait(timeout: 120) {
            switch scenario {
            case "quota": return model.limitUntil != nil && model.activeID == nil
            case "relogin": return model.loginProblem != nil && model.activeID == nil
            default: return finished(model)
            }
        }
        summary(model)
        var ok = check(ended, "Ende erreicht")
        switch scenario {
        case "quota":
            let done = model.items.filter { $0.state == .done }.count
            ok = check(done == 2 && model.items.filter { $0.state == .queued }.count == count - 2,
                       "2 fertig, der Rest wartet") && ok
            if let until = model.limitUntil {
                ok = check(abs(until.timeIntervalSince(QuotaCounter.nextReset(after: Date())) - 300) < 5,
                           "weiter 5 Minuten nach Mitternacht Pazifikzeit (\(Fmt.moment(until)))") && ok
            }
            _ = wait(timeout: 2) { false }
            ok = check(model.activeID == nil, "kein weiterer Versuch vor dem neuen Tag") && ok
        case "relogin":
            ok = check(model.items.allSatisfy { $0.state == .needsLogin }, "alle Videos von Kanal A warten auf Anmeldung") && ok
            ok = check(model.notice?.title == "Neue Anmeldung nötig", "Hinweis angezeigt") && ok
        default:
            ok = check(model.items.allSatisfy { $0.state == .done && $0.videoID != nil }, "alle \(count) fertig") && ok
            ok = check(model.quota.today() >= count, "Uploads im Tageszähler") && ok
        }
        return ok ? 0 : 1

    case "channels":
        let model = AppModel.shared
        guard setUp(model, folder: folder), signIn(model, channel: "UC_B") else { return 1 }
        model.settings.targetChannelID = "UC_A"
        model.start(model.items[0].id)
        model.settings.targetChannelID = "UC_B"
        model.startAll()
        let ended = wait(timeout: 120) { finished(model) }
        summary(model)
        let channels = model.items.map { $0.channelID ?? "-" }
        var ok = check(ended && model.items.allSatisfy { $0.state == .done }, "alle fertig")
        ok = check(channels == ["UC_A"] + Array(repeating: "UC_B", count: model.items.count - 1),
                   "erstes Video auf Kanal A, der Rest auf Kanal B") && ok
        return ok ? 0 : 1

    case "quit":
        let model = AppModel.shared
        guard setUp(model, folder: folder) else { return 1 }
        model.startAll()
        let reached = wait(timeout: 60) { (model.items.first?.sentBytes ?? 0) >= 1 << 20 }
        model.prepareForQuit()
        _ = wait(timeout: 0.5) { false }
        summary(model)
        let first = model.items.first
        return check(reached && first?.state == .queued && first?.sessionURL != nil,
                     "nach 1 MB unterbrochen, Sitzung gespeichert") ? 0 : 1

    case "resume":
        let model = AppModel.shared
        installBrowser()
        let session = model.items.first?.sessionURL
        let ended = wait(timeout: 120) { finished(model) }
        summary(model)
        var ok = check(session != nil, "Sitzung aus dem letzten Lauf geladen")
        ok = check(ended && model.items.allSatisfy { $0.state == .done }, "nach dem Neustart alle fertig") && ok
        return ok ? 0 : 1

    case "problems":
        let model = AppModel.shared
        guard setUp(model, folder: folder) else { return 1 }
        let bad = model.items.filter { !model.problems($0).isEmpty }
        for item in bad { print("  Problem: \(item.fileName): \(model.problems(item).joined(separator: "; "))") }
        model.startAll()
        let ended = wait(timeout: 120) { finished(model) }
        summary(model)
        var ok = check(ended && bad.count == 2, "zwei Videos mit Problemen erkannt")
        ok = check(bad.allSatisfy { model.item($0.id)?.state == .ready }, "sie bleiben stehen") && ok
        ok = check(model.items.filter { $0.state == .done }.count == model.items.count - 2, "die anderen sind fertig") && ok
        // Fixed by hand, the video goes up.
        if let long = bad.first(where: { $0.fileName.count > 100 }) {
            model.setMetadata(long.id, title: "Kurzer Titel", description: nil)
            model.start(long.id)
            _ = wait(timeout: 60) { finished(model) }
            ok = check(model.item(long.id)?.state == .done && model.item(long.id)?.sentTitle == "Kurzer Titel",
                       "nach dem Kürzen hochgeladen") && ok
        }
        return ok ? 0 : 1

    case "edit", "editperm", "editquota":
        let model = AppModel.shared
        guard setUp(model, folder: nil) else { return 1 }
        model.settings.expandDates = true
        model.settings.bandUppercase = true
        let editor = model.editor
        editor.channelID = "UC_A"
        editor.load()
        var ok = check(wait(timeout: 20) { !editor.loading } && editor.problem == nil && editor.loadedAt != nil,
                       "Kanal-Videos geladen")
        func video(_ id: String) -> RemoteVideo? { editor.videos.first { $0.id == id } }
        for item in editor.videos {
            let proposal = editor.proposal(item)
            print("  \(item.id): „\(item.title)“ → „\(proposal.title)“, Änderung \(editor.hasChange(item)), "
                  + "angehakt \(editor.isSelected(item)), Datei \(item.fileName ?? "-")")
        }
        ok = check(editor.videos.map(\.id) == ["d-1", "d-2", "d-3", "d-5"] && editor.others == 1,
                   "4 private Videos über mehrere Seiten, das öffentliche nicht") && ok
        if scenario == "editquota" {
            // Without file names {dateiname} becomes the title, so d-3 ("Datei: Fertig.mp4") changes too.
            ok = check(editor.selected.map(\.id) == ["d-1", "d-2", "d-3"] && editor.fitting == 0,
                       "ohne Dateinamen: d-1, d-2 und d-3 angehakt") && ok
        } else {
            ok = check(editor.selected.map(\.id) == ["d-1", "d-2"], "d-1 und d-2 angehakt") && ok
            ok = check(editor.listed.map(\.id) == ["d-1", "d-2", "d-5"] && editor.fitting == 1,
                       "d-3 passt schon, d-5 hat ein Problem") && ok
        }
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        if let first = video("d-1") {
            let proposal = editor.proposal(first)
            let title = "BLAUE STUNDE 02.04.2005 Kulturhaus"
            let file = scenario == "editquota" ? title : "Blaue_Stunde 02.04.05 Kulturhaus +kamera video+.mp4"
            ok = check(proposal.title == title
                       && proposal.description == "\(title)\n\n© \(year) Testkanal. Alle Rechte vorbehalten.\nDatei: \(file)",
                       "Vorschlag für d-1: Datum, Bandname, ohne +kamera video+") && ok
        }
        if let second = video("d-2") {
            ok = check(editor.proposal(second).title == "Probe", "Rest-Bindestrich entfernt") && ok
        }
        if let bad = video("d-5") {
            ok = check(!editor.problems(bad).isEmpty && !editor.isSelected(bad), "d-5 nicht anwählbar") && ok
        }

        switch scenario {
        case "edit":
            ok = check(model.account("UC_A")?.mayEdit == true && editor.canEdit, "Recht zum Ändern erteilt") && ok
            // Only d-1 first, then the rest.
            if let second = video("d-2") { editor.setSelected(second, false) }
            ok = check(editor.selected.map(\.id) == ["d-1"], "d-2 abgewählt") && ok
            editor.apply()
            ok = check(wait(timeout: 20) { !editor.applying } && editor.outcomes["d-1"] == .done
                       && editor.outcomes["d-2"] == nil, "d-1 geändert, d-2 nicht") && ok
            if let second = video("d-2") { editor.setSelected(second, true) }
            ok = check(editor.selected.map(\.id) == ["d-2"], "danach ist nur d-2 offen") && ok
            editor.apply()
            ok = check(wait(timeout: 20) { !editor.applying } && editor.outcomes["d-2"] == .done
                       && editor.problem == nil, "d-2 geändert") && ok
            let backups = (try? FileManager.default.contentsOfDirectory(at: ChannelEditor.backupFolder,
                                                                        includingPropertiesForKeys: nil)) ?? []
            ok = check(backups.count == 2, "zwei Sicherungsdateien") && ok
            let saved = backups.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
            ok = check(saved.contains("Blaue_Stunde 02 04 05 Kulturhaus +kamera video+") && saved.contains("Alte Beschreibung"),
                       "alte Titel und Beschreibungen gesichert") && ok
            editor.load()
            ok = check(wait(timeout: 20) { !editor.loading } && editor.selected.isEmpty
                       && editor.listed.map(\.id) == ["d-5"], "nach dem Neuladen ist nichts mehr offen") && ok
        case "editperm":
            ok = check(model.account("UC_A")?.mayEdit == false && !editor.canEdit, "Konto ohne Recht zum Ändern") && ok
            editor.apply()
            _ = wait(timeout: 20) { !editor.applying }
            print("  Hinweis: \(editor.problem ?? "-")")
            ok = check(editor.problem?.contains("YouTube-Konto verwalten") == true
                       && editor.outcomes["d-1"] != .done && editor.outcomes["d-2"] == nil,
                       "hält beim ersten Video an und nennt die Berechtigung") && ok
        default:
            ok = check(editor.videos.allSatisfy { $0.fileName == nil }, "ohne Dateinamen geladen") && ok
            editor.apply()
            _ = wait(timeout: 20) { !editor.applying }
            print("  Hinweis: \(editor.problem ?? "-")")
            ok = check(editor.outcomes["d-1"] == .done && editor.problem?.contains("Tageskontingent") == true,
                       "d-1 geändert, dann Kontingent aufgebraucht") && ok
            ok = check(editor.changesToday.today() == 1, "eine Änderung gezählt") && ok
        }
        return ok ? 0 : 1

    case "broken":
        let model = AppModel.shared
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: AppPaths.support.path))?
            .filter { $0.hasPrefix("state-defekt-") } ?? []
        print("Geladen: \(model.items.count) Einträge, beiseitegelegt: \(kept)")
        return check(model.items.isEmpty && kept.count == 1, "unlesbare state.json beiseitegelegt") ? 0 : 1

    default:
        print("Unbekanntes Szenario \(scenario)")
        return 2
    }
}

let status = MainActor.assumeIsolated { run() }
for line in LogFile.tail(limit: 40) { print("  | \(line)") }
exit(status)
