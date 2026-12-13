// Copyright David Sansome
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation
import UIKit
import WaniKaniAPI

class DeveloperOptionsViewController: SettingsTableViewController, TKMViewController {
  private let services: TKMServices
  private var model: TableModel?

  init(services: TKMServices) {
    self.services = services
    if #available(iOS 13.0, *) {
      super.init(style: .insetGrouped)
    } else {
      super.init(style: .grouped)
    }
    navigationItem.title = "Developer options"
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // MARK: - TKMViewController

  var canSwipeToGoBack: Bool { true }

  // MARK: - UIViewController

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    navigationController?.isNavigationBarHidden = false
    rerender()
  }

  private func rerender() {
    let model = MutableTableModel(tableView: tableView)

    model.add(section: "WaniKani API")
    model.add(BasicModelItem(style: .subtitle,
                             title: "API base URL",
                             subtitle: Settings.apiBaseUrl,
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapApiBaseUrl()
      })

    model.add(section: "Diagnostics")
    model.add(BasicModelItem(style: .subtitle,
                             title: "Export local database",
                             subtitle: "To attach to bug reports or email to the developer",
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapExportDatabase()
      })

    model.add(BasicModelItem(style: .subtitle,
                             title: "Export translations database",
                             subtitle: "To attach to bug reports or email to the developer",
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapExportTranslationsDatabaseToCsv()
      })

    model.add(BasicModelItem(style: .subtitle,
                             title: "Import translations database",
                             subtitle: "To attach to bug reports or email to the developer",
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapImportTranslationsDatabaseFromCsv()
      })

    model.add(BasicModelItem(style: .subtitle,
                             title: "Clear avatar image cache",
                             subtitle: "If your avatar isn't loading, try clearing the image cache.",
                             accessoryType: .none) { [unowned self] in didTapClearImageCache() })

    self.model = model
    styleRows(model)
    model.reloadTable()
  }

  // MARK: - Tap handlers

  private func didTapApiBaseUrl() {
    ApiBaseUrlAlert.present(from: self) { [unowned self] url in
      services.client.baseUrl = url
      rerender()
    }
  }

  private func didTapExportDatabase() {
    let c = UIActivityViewController(activityItems: [LocalCachingClient.databaseUrl()],
                                     applicationActivities: nil)
    present(c, animated: true, completion: nil)
  }

  private func didTapExportTranslationsDatabaseToCsv() {
    let translations = services.localCachingClient.getTranslations()
    if translations.isEmpty {
      let alert = UIAlertController(title: "No translations found",
                                    message: "There are no translations in the database to export.",
                                    preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
      present(alert, animated: true, completion: nil)
      return
    }

    let csv = makeCSV(translations: translations, delimiter: ";", includeBOM: true)
    guard let csv = csv else {
      let alert = UIAlertController(title: "Error creating CSV",
                                    message: "There was an error creating the CSV file.",
                                    preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
      present(alert, animated: true, completion: nil)
      return
    }
    let c = UIActivityViewController(activityItems: [csv],
                                     applicationActivities: nil)
    present(c, animated: true, completion: nil)
  }

  private func didTapImportTranslationsDatabaseFromCsv() {
    let url: URL = FileManager.default.temporaryDirectory.appendingPathComponent("translations.csv")

    var updatedCount = 0
    if let content = readCSVFile(from: url) {
      let translations = importCSV(content: content)
      for translation in translations {
        if let targetLang = TranslationLanguage(rawValue: translation.targetLang),
           let translationToCompare = services.localCachingClient
           .getTranslation(subjectId: translation.subjectID, targetLang: targetLang) {
          if translationToCompare != translation {
            services.localCachingClient.saveTranslation(translation: translation)
            updatedCount += 1
          }
        }
      }
    }

    NSLog("Updated translations: \(updatedCount)")
    let alert = UIAlertController(title: "Import translations finished",
                                  message: "\(updatedCount) translations were updated in the database.",
                                  preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
    present(alert, animated: true, completion: nil)
  }

  /// Lee el contenido del CSV en una URL
  /// - Parameter url: URL del archivo CSV a leer
  /// - Returns: Contenido del CSV como String, o nil si falla
  private func readCSVFile(from url: URL) -> String? {
    // Acceso con seguridad a recurso externo
    let accessGranted = url.startAccessingSecurityScopedResource()
    defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }

    do {
      NSLog("Importing CSV: url=\(url) ")
      let data = try Data(contentsOf: url)
      guard let content = String(data: data, encoding: .utf8) else {
        NSLog("Error: no se pudo decodificar el contenido como UTF‑8 para \(url)")
        return nil
      }
      return content
    } catch {
      NSLog("Error al leer el CSV en \(url): \(error.localizedDescription)")
      return nil
    }
  }

  /// Importa los datos de un CSV
  private func importCSV(content: String) -> [TKMTranslatedSubject] {
    let lines = content.components(separatedBy: .newlines)
    guard lines.count > 1 else { return [] }

    var importedTranslations: [TKMTranslatedSubject] = []
    for line in lines.dropFirst() {
      let parsedRow = parseCSVRow(line, delimiter: ";")
      guard parsedRow.count == 17 else { continue }

      var translation = TKMTranslatedSubject()
      translation.subjectID = Int64(parsedRow[0]) ?? 0
      if !parsedRow[1].isEmpty { translation.targetLang = parsedRow[1] }
      if !parsedRow[2].isEmpty { translation.originalHash = parsedRow[2] }
      if !parsedRow[3].isEmpty { translation.radicalMnemonic = parsedRow[3] }
      if !parsedRow[4].isEmpty { translation.radicalDeprecatedMnemonic = parsedRow[4] }
      if !parsedRow[5].isEmpty { translation.kanjiMeaningMnemonic = parsedRow[5] }
      if !parsedRow[6].isEmpty { translation.kanjiMeaningHint = parsedRow[6] }
      if !parsedRow[7].isEmpty { translation.kanjiReadingMnemonic = parsedRow[7] }
      if !parsedRow[8].isEmpty { translation.kanjiReadingHint = parsedRow[8] }
      if !parsedRow[9].isEmpty { translation.vocabularyMeaningExplanation = parsedRow[9] }
      if !parsedRow[10].isEmpty { translation.vocabularyReadingExplanation = parsedRow[10] }
      if !parsedRow[11].isEmpty {
        translation.vocabularySentenceEnglish = parsedRow[11].components(separatedBy: " | ")
      }
      if !parsedRow[12].isEmpty {
        translation.readingMnemonicUsesEnglish = parsedRow[12].lowercased() == "true"
      }
      if !parsedRow[13].isEmpty {
        translation.readingExplanationUsesEnglish = parsedRow[13].lowercased() == "true"
      }
      translation.createdAt = Int32(parsedRow[14]) ?? 0
      translation.updatedAt = Int32(parsedRow[15]) ?? 0
      translation.translationVersion = Int32(parsedRow[16]) ?? 0
      importedTranslations.append(translation)
    }

    NSLog("[Import] finished")
    return importedTranslations
  }

  func parseCSVRow(_ line: String, delimiter: Character = ";") -> [String] {
    var fields: [String] = []
    var current = ""
    var insideQuotes = false
    var iterator = line.makeIterator()

    while let char = iterator.next() {
      if char == "\"" {
        if insideQuotes {
          // Mira si el siguiente carácter también es " (comilla escapada "")
          var lookahead = iterator
          if let nextChar = lookahead.next(), nextChar == "\"" {
            current.append("\"")
            iterator = lookahead
          } else {
            insideQuotes = false
          }
        } else {
          insideQuotes = true
        }
      } else if char == delimiter && !insideQuotes {
        fields.append(current)
        current = ""
      } else {
        current.append(char)
      }
    }

    fields.append(current)
    return fields
  }

  // MARK: - CSV Export/Import

  private enum CSVCell {
    case quotedString(String?)
    case int64(Int64?)
    case int32(Int32?)
    case bool(Bool?)
    case quotedStringList([String], joiner: String = " | ")

    func formatted(delimiter _: String) -> String {
      switch self {
      case let .quotedString(value):
        return quoteAlways(value ?? "")
      case let .int64(value):
        return value.map(String.init) ?? ""
      case let .int32(value):
        return value.map(String.init) ?? ""
      case let .bool(value):
        return value.map(String.init) ?? ""
      case let .quotedStringList(values, joiner):
        return quoteAlways(values.joined(separator: joiner))
      }
    }

    private func quoteAlways(_ text: String) -> String {
      let escaped = text.replacingOccurrences(of: "\"", with: "\"\"")
      return "\"\(escaped)\""
    }
  }

  func makeCSV(translations: [TKMTranslatedSubject],
               delimiter: String = ",",
               includeBOM: Bool = false) -> URL? {
    let headers = [
      "subject_id",
      "target_lang",
      "original_hash",
      "radical_mnemonic",
      "radical_deprecated_mnemonic",
      "kanji_meaning_mnemonic",
      "kanji_meaning_hint",
      "kanji_reading_mnemonic",
      "kanji_reading_hint",
      "vocabulary_meaning_explanation",
      "vocabulary_reading_explanation",
      "vocabulary_sentence_english",
      "reading_mnemonic_uses_english",
      "reading_explanation_uses_english",
      "created_at",
      "updated_at",
      "translation_version",
    ]

    let dataRows: [[String]] = translations.map { item in
      let cells: [CSVCell] = [
        .int64(item.hasSubjectID ? item.subjectID : nil),
        .quotedString(item.hasTargetLang ? item.targetLang : nil),
        .quotedString(item.hasOriginalHash ? item.originalHash : nil),
        .quotedString(item.hasRadicalMnemonic ? item.radicalMnemonic : nil),
        .quotedString(item.hasRadicalDeprecatedMnemonic ? item.radicalDeprecatedMnemonic : nil),
        .quotedString(item.hasKanjiMeaningMnemonic ? item.kanjiMeaningMnemonic : nil),
        .quotedString(item.hasKanjiMeaningHint ? item.kanjiMeaningHint : nil),
        .quotedString(item.hasKanjiReadingMnemonic ? item.kanjiReadingMnemonic : nil),
        .quotedString(item.hasKanjiReadingHint ? item.kanjiReadingHint : nil),
        .quotedString(item.hasVocabularyMeaningExplanation ? item
          .vocabularyMeaningExplanation : nil),
        .quotedString(item.hasVocabularyReadingExplanation ? item
          .vocabularyReadingExplanation : nil),
        .quotedStringList(item.vocabularySentenceEnglish),
        .bool(item.hasReadingMnemonicUsesEnglish ? item.readingMnemonicUsesEnglish : nil),
        .bool(item.hasReadingExplanationUsesEnglish ? item.readingExplanationUsesEnglish : nil),
        .int32(item.hasCreatedAt ? item.createdAt : nil),
        .int32(item.hasUpdatedAt ? item.updatedAt : nil),
        .int32(item.hasTranslationVersion ? item.translationVersion : nil),
      ]

      return cells.map { $0.formatted(delimiter: delimiter) }
    }

    let quotedHeaders = headers.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }
    let allRows = [quotedHeaders] + dataRows
    let csvString = allRows.map { $0.joined(separator: delimiter) }.joined(separator: "\n")
    let finalString = includeBOM ? "\u{FEFF}" + csvString : csvString

    let csv = finalString
    let fileName = "translations.csv"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
    do {
      try csv.write(to: url, atomically: true, encoding: .utf8)
      NSLog("Éxito escribiendo CSV: \(url)")
      return url
    } catch {
      NSLog("Error escribiendo CSV: \(error.localizedDescription)")
      return nil
    }
  }

  private func didTapClearImageCache() {
    HNKCache.shared().removeAllImages()
    let c = UIAlertController(title: "Image cache cleared", message: nil, preferredStyle: .alert)
    c.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
    present(c, animated: true, completion: nil)
  }
}
