import SwiftUI

struct AccountView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmSignOut: Account?
    @State private var showSetup = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                Text("Google-Konto und Kanäle")
                    .font(.title2.weight(.semibold))

                StepRow(number: 1, title: "Client-Datei aus der Google Cloud Console", done: model.client != nil) {
                    if let client = model.client {
                        Text("Eingelesen\(client.projectID.map { " – Projekt „\($0)“" } ?? ""). UploadHub hat eine Kopie "
                             + "gespeichert; die heruntergeladene Datei wird nicht mehr gebraucht.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Andere Datei einlesen …") { model.chooseClientFile() }
                    } else {
                        Text("Die Datei client_secret_….json eines OAuth-Clients vom Typ „Desktopanwendung“. "
                             + "Sie verbindet UploadHub mit deinem Cloud-Projekt, in dem die YouTube Data API v3 aktiviert ist.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Client-Datei wählen …") { model.chooseClientFile() }
                            .primaryAction()
                    }
                    DisclosureGroup("So wird das Cloud-Projekt eingerichtet", isExpanded: $showSetup) {
                        SetupGuide().padding(.top, 6)
                    }
                    .foregroundStyle(.secondary)
                }

                StepRow(number: 2, title: "Kanäle anmelden", done: !model.accounts.isEmpty) {
                    Text("Google zeigt im Browser die Auswahl von Konto und Kanal. Hat dein Konto mehrere Kanäle, meldest du "
                         + "jeden einzeln an und wählst unter „Videos“, wohin hochgeladen wird.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.accounts.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(model.accounts) { account in
                                ChannelRow(account: account) { confirmSignOut = account }
                                if account.id != model.accounts.last?.id { Divider() }
                            }
                        }
                        .padding(.horizontal, 12)
                        .background(Color(nsColor: Darcula.surface), in: RoundedRectangle(cornerRadius: 8))
                    }
                    if let problem = model.loginProblem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color(nsColor: Darcula.warn))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 12) {
                        if model.signingIn {
                            ProgressView().controlSize(.small)
                            Text("Bitte im Browser anmelden und den Kanal wählen …")
                                .foregroundStyle(.secondary)
                            Button("Abbrechen") { model.cancelSignIn() }
                        } else {
                            Button(model.accounts.isEmpty ? "Mit Google anmelden" : "Weiteren Kanal anmelden") {
                                model.signIn()
                            }
                            .primaryAction()
                            .disabled(model.client == nil)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        hint("Google warnt „Google hat diese App nicht überprüft“: auf den Link „Weiter“ klicken, "
                             + "nicht auf den blauen Knopf „Zurück“. Das ist deine eigene App im Testmodus.")
                        hint("Alle Häkchen setzen: „YouTube-Videos verwalten“ zum Hochladen, „YouTube-Konto "
                             + "verwalten“ zum nachträglichen Ändern von Titel und Beschreibung unter „Kanal-Videos“.")
                        hint("Safari meldet danach eventuell „Diese Verbindung ist nicht sicher“: auf „Fortfahren“ "
                             + "klicken. Die Adresse 127.0.0.1 ist dein eigener Mac, dort nimmt UploadHub die Anmeldung "
                             + "entgegen.")
                        hint("Im Testmodus läuft die Anmeldung nach 7 Tagen ab. Dann hält UploadHub an und fragt nach "
                             + "einer neuen Anmeldung; der Upload geht danach an derselben Stelle weiter.")
                    }
                }

                StepRow(number: 3, title: "Tageskontingent", done: false) {
                    Text("Google erlaubt einem Cloud-Projekt standardmäßig 100 Uploads pro Tag. Der Tag beginnt um "
                         + "Mitternacht Pazifikzeit (\(resetClock) deutscher Zeit). Ist das Kontingent aufgebraucht, wartet "
                         + "UploadHub und macht danach von selbst weiter.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Heute begonnen: \(model.uploadsToday) von 100")
                        .monospacedDigit()
                    if let until = model.limitUntil {
                        Label("\(model.limitReason ?? "Tageslimit erreicht") – weiter \(Fmt.moment(until))",
                              systemImage: "hourglass")
                            .foregroundStyle(Color(nsColor: Darcula.warn))
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Google-Konto")
        .confirmationDialog("„\(confirmSignOut?.channelTitle ?? "")“ abmelden?", isPresented: Binding(
            get: { confirmSignOut != nil },
            set: { if !$0 { confirmSignOut = nil } }
        ), presenting: confirmSignOut) { account in
            Button("Abmelden", role: .destructive) { model.signOut(account.channelID) }
        } message: { _ in
            Text("UploadHub widerruft die Anmeldung bei Google. Laufende Uploads für diesen Kanal werden angehalten "
                 + "und gehen nach einer neuen Anmeldung weiter.")
        }
    }

    private var resetClock: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "H:mm"
        formatter.timeZone = .current
        return formatter.string(from: QuotaCounter.nextReset(after: Date())) + " Uhr"
    }

    private func hint(_ text: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "info.circle")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

private struct ChannelRow: View {
    @Environment(AppModel.self) private var model
    let account: Account
    let signOut: () -> Void

    var body: some View {
        let needsLogin = model.items.contains { $0.state == .needsLogin && $0.channelID == account.channelID }
        HStack(spacing: 10) {
            Image(systemName: needsLogin ? "exclamationmark.triangle.fill" : "play.rectangle.fill")
                .foregroundStyle(Color(nsColor: needsLogin ? Darcula.warn : Darcula.ink))
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.channelTitle).font(.headline)
                Text(needsLogin ? "Neue Anmeldung nötig" : "Angemeldet \(Fmt.moment(account.signedInAt))"
                     + (account.mayEdit ? "" : " · nur Hochladen"))
                    .font(.caption)
                    .foregroundStyle(needsLogin ? Color(nsColor: Darcula.warn) : .secondary)
                    .help(account.mayEdit ? "" : "Für „Kanal-Videos“ fehlt die Berechtigung „YouTube-Konto verwalten“. "
                          + "„Neu anmelden“ und dort alle Häkchen setzen.")
            }
            Spacer()
            if model.settings.targetChannelID == account.channelID {
                Text("Ziel für Uploads")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(nsColor: Darcula.selection), in: Capsule())
                    .foregroundStyle(.white)
            }
            Button("Neu anmelden") { model.signIn() }
                .disabled(model.signingIn || model.client == nil)
                .help("Im Browser denselben Kanal wählen")
            Button("Abmelden …", action: signOut)
        }
        .padding(.vertical, 10)
    }
}

/// The setup in the Cloud Console, short.
private struct SetupGuide: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line("1.", "console.cloud.google.com → Projekt wählen oder anlegen.")
            line("2.", "APIs und Dienste → Bibliothek → „YouTube Data API v3“ → Aktivieren.")
            line("3.", "Google Auth Platform → Erste Schritte: App-Name, Support-E-Mail, Zielgruppe „Extern“, Kontakt-E-Mail.")
            line("4.", "Zielgruppe → Testnutzer → das Google-Konto mit den Kanälen eintragen. Ein Kanal in einem "
                 + "Brand-Konto braucht einen eigenen Eintrag mit dessen Adresse (…@pages.plusgoogle.com): "
                 + "myaccount.google.com/brandaccounts → Brand-Konto → „Kontoprofil aufrufen“.")
            line("5.", "Clients → Client erstellen → Typ „Desktopanwendung“ → Erstellen → „JSON herunterladen“.")
            Link("Google Cloud Console öffnen", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                .padding(.top, 4)
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    private func line(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(number).monospacedDigit()
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
