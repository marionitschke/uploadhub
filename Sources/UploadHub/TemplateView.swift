import SwiftUI

struct TemplateView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let sampleName = model.items.first(where: { $0.isEditable })?.fileName
            ?? model.items.first?.fileName ?? "Sommerfest_2019_Stadthalle.mp4"
        let sampleTitle = model.templateTitle(sampleName)
        let sampleDescription = Metadata.description(template: model.settings.descriptionTemplate, title: sampleTitle,
                                                     fileName: sampleName)
        let problems = Metadata.descriptionProblems(sampleDescription) + Metadata.tagProblems(model.tags)

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Gilt für alle Videos, deren Upload noch nicht begonnen hat. Einzelne Videos lassen sich unter "
                     + "„Videos“ mit dem Stift anpassen.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Der Titel ist der Dateiname ohne Endung.")
                        Toggle("Unterstriche als Leerzeichen", isOn: $model.settings.underscoresAsSpaces)
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("Aus dem Titel entfernen")
                            VStack(alignment: .leading, spacing: 4) {
                                TextField("z. B. +kamera video+", text: $model.settings.removeFromTitle)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: 360, alignment: .leading)
                                Text("Mehrere durch Komma trennen. Groß- und Kleinschreibung ist egal; übrig gebliebene "
                                     + "Bindestriche am Anfang oder Ende fallen mit weg.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        ruleToggle("Datum ausschreiben", isOn: $model.settings.expandDates,
                                   "Tag, Monat, Jahr: „02 04 05“ und „02.04.05“ werden zu „02.04.2005“, „02 04 98“ zu "
                                   + "„02.04.1998“.")
                        ruleToggle("Bandname in Großbuchstaben", isOn: $model.settings.bandUppercase,
                                   "Alles vor dem Datum: „Abendrot 12 03 05 Stadthalle …“ wird zu „ABENDROT 12.03.2005 "
                                   + "Stadthalle …“. Ein „am“ direkt vor dem Datum bleibt klein, ein Bindestrich beendet den Namen. Ohne Datum zählt eine "
                                   + "Jahreszahl („Rost 1999 …“); Titel ohne beides bleiben, wie sie sind.")
                        HStack(spacing: 8) {
                            Text(sampleName).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text("„\(sampleTitle)“").fontWeight(.medium)
                                .layoutPriority(1)
                        }
                        .lineLimit(1)
                        .truncationMode(.middle)
                        Text("YouTube erlaubt höchstens \(Metadata.titleLimit) Zeichen und kein < oder >. Videos, deren Titel "
                             + "nicht passt, werden in der Liste markiert und nicht hochgeladen.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("Titel").font(.headline)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        TextEditor(text: $model.settings.descriptionTemplate)
                            .font(.body)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(minHeight: 140)
                            .background(Color(nsColor: Darcula.background), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: Darcula.border)))
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text("Platzhalter:").foregroundStyle(.secondary)
                            ForEach(Metadata.placeholders, id: \.key) { placeholder in
                                Text(placeholder.key)
                                    .font(.system(.callout, design: .monospaced))
                                    .help(placeholder.meaning)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Text("\(sampleDescription.utf8.count) von \(Metadata.descriptionLimit) Bytes")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Text("{titel} = Titel des Videos, {dateiname} = Dateiname mit Endung, {jahr} = aktuelles Jahr.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                } label: {
                    Text("Beschreibung").font(.headline)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(sampleTitle).font(.headline)
                        Text(sampleDescription)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(problems, id: \.self) { problem in
                            Label(problem, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color(nsColor: Darcula.warn))
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: Darcula.background), in: RoundedRectangle(cornerRadius: 6))
                    .padding(4)
                } label: {
                    Text("Vorschau für \(sampleName)").font(.headline).lineLimit(1).truncationMode(.middle)
                }

                GroupBox {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 12) {
                        GridRow {
                            Text("Sichtbarkeit")
                                .gridColumnAlignment(.leading)
                            Picker("Sichtbarkeit", selection: $model.settings.privacy) {
                                ForEach(Settings.Privacy.allCases) { Text($0.label).tag($0) }
                            }
                            .labelsHidden()
                            .darculaSegments()
                            .frame(maxWidth: 420, alignment: .leading)
                        }
                        GridRow {
                            Text("Kategorie")
                            Picker("Kategorie", selection: $model.settings.categoryID) {
                                ForEach(Settings.categories, id: \.id) { Text($0.name).tag($0.id) }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260, alignment: .leading)
                        }
                        GridRow {
                            Text("Sprache")
                            Picker("Sprache", selection: $model.settings.language) {
                                ForEach(Settings.languages, id: \.code) { Text($0.name).tag($0.code) }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260, alignment: .leading)
                        }
                        GridRow {
                            Text("Zielgruppe")
                            Picker("Zielgruppe", selection: $model.settings.madeForKids) {
                                Text("Nicht speziell für Kinder").tag(false)
                                Text("Speziell für Kinder").tag(true)
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260, alignment: .leading)
                        }
                        GridRow {
                            Text("Tags")
                            VStack(alignment: .leading, spacing: 4) {
                                TextField("z. B. Konzert, Stadthalle", text: $model.settings.tags)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: 420, alignment: .leading)
                                Text("Durch Komma getrennt, optional.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        GridRow {
                            Text("Abonnenten")
                            VStack(alignment: .leading, spacing: 4) {
                                Toggle("Bei öffentlichen Videos benachrichtigen", isOn: $model.settings.notifySubscribers)
                                Text("Aus, damit 200 Uploads keine 200 Benachrichtigungen auslösen.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("Für alle Videos").font(.headline)
                }
                Text("„Privat“ ist wie ein Entwurf: Nur du siehst das Video in YouTube Studio und veröffentlichst es dort, "
                     + "wenn du so weit bist.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Vorlage")
    }

    private func ruleToggle(_ title: String, isOn: Binding<Bool>, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(title, isOn: isOn)
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 20)
                .frame(maxWidth: 560, alignment: .leading)
        }
    }
}
