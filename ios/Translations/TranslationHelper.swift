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
import WaniKaniAPI

/// Delimiter used for every CSV read and written by `TranslationHelper`.
private let csvDelimiter: Character = ";"

/// Separator used to join `vocabularySentenceEnglish` into a single CSV cell.
/// Backslashes and pipes inside a sentence are escaped with a backslash.
private let sentenceSeparator = " | "

enum TranslationHelperError: Error {
  case noTranslations
  case createCSVError
  case writeCSVError
  case readCSVError
  case decodeCSVError
  case invalidHeader
  case emptyCSV
  case invalidLanguage(code: String)
  case fileNotFound(URL)

  private var copy: (title: String, description: String) {
    switch self {
    case .noTranslations:
      return ("No translations found",
              "There are no translations in the database.")
    case .createCSVError:
      return ("Error creating CSV",
              "There was an error creating the CSV file.")
    case .writeCSVError:
      return ("Error writing CSV",
              "There was an error writing the CSV file.")
    case .readCSVError:
      return ("Error reading CSV",
              "There was an error reading the CSV file.")
    case .decodeCSVError:
      return ("Error decoding CSV",
              "The CSV file is not valid UTF-8 text.")
    case .invalidHeader:
      return ("Invalid CSV header",
              "The first row does not match the expected columns. " +
                "The file must use '\(csvDelimiter)' as the delimiter.")
    case .emptyCSV:
      return ("Empty CSV",
              "The CSV file does not contain any translations.")
    case let .invalidLanguage(code):
      return ("Invalid language",
              "Unsupported target language '\(code)'.")
    case let .fileNotFound(url):
      return ("CSV file not found",
              "Could not find the CSV file at \(url.path).")
    }
  }

  var title: String { copy.title }
  var description: String { copy.description }
}

/// Outcome of a CSV import, one counter per kind of row.
struct TranslationImportResult {
  /// Rows that differed from the database and were saved.
  var updated = 0
  /// Rows identical to the translation already in the database.
  var unchanged = 0
  /// Rows whose subject has no translation in the database (the import never inserts).
  var missing = 0
  /// Rows skipped because of a wrong column count or an invalid value.
  var malformed = 0

  var summary: String {
    "Updated: \(updated)\n" +
      "Unchanged: \(unchanged)\n" +
      "Not found in the database: \(missing)\n" +
      "Invalid rows skipped: \(malformed)"
  }
}

// MARK: - CSV Export/Import

class TranslationHelper {
  private let services: TKMServices

  init(services: TKMServices) {
    self.services = services
  }

  // MARK: - Columns

  /// Single source of truth for the CSV layout. The raw value is the header name and the
  /// declaration order is the column order.
  private enum Column: String, CaseIterable {
    case subjectID = "subject_id"
    case targetLang = "target_lang"
    case originalHash = "original_hash"
    case radicalMnemonic = "radical_mnemonic"
    case radicalDeprecatedMnemonic = "radical_deprecated_mnemonic"
    case kanjiMeaningMnemonic = "kanji_meaning_mnemonic"
    case kanjiMeaningHint = "kanji_meaning_hint"
    case kanjiReadingMnemonic = "kanji_reading_mnemonic"
    case kanjiReadingHint = "kanji_reading_hint"
    case vocabularyMeaningExplanation = "vocabulary_meaning_explanation"
    case vocabularyReadingExplanation = "vocabulary_reading_explanation"
    case vocabularySentenceEnglish = "vocabulary_sentence_english"
    case readingMnemonicUsesEnglish = "reading_mnemonic_uses_english"
    case readingExplanationUsesEnglish = "reading_explanation_uses_english"
    case createdAt = "created_at"
    case updatedAt = "updated_at"
    case translationVersion = "translation_version"
  }

  // MARK: - Import

  func importTranslationsFromCSV(url: URL) throws -> TranslationImportResult {
    NSLog("importTranslationsFromCSV \(url)")

    // He comentado esto porque en iPhone no funciona :(
//    guard FileManager.default.fileExists(atPath: url.path) else {
//      throw TranslationHelperError.fileNotFound(url)
//    }

    let content = try readCSVFile(from: url)

    // Every row is parsed and validated before anything is saved, so a file-level error
    // (invalid header, unsupported language) never leaves the database partially updated.
    let parsed = try parseTranslations(from: content)

    var result = TranslationImportResult()
    result.malformed = parsed.malformedCount

    var changed: [TKMTranslatedSubject] = []
    for (translation, language) in parsed.translations {
      guard let existingTranslation = services.localCachingClient
        .getTranslation(subjectId: translation.subjectID,
                        targetLang: language)
      else {
        result.missing += 1
        continue
      }

      if existingTranslation == translation {
        result.unchanged += 1
      } else {
        changed.append(translation)
      }
    }

    for translation in changed {
      services.localCachingClient.saveTranslation(translation: translation)
    }
    result.updated = changed.count
    return result
  }

  /// Reads the contents of the CSV file at the given URL.
  /// - Parameter url: URL of the CSV file to read.
  /// - Returns: The file contents as a String.
  /// - Throws: `readCSVError` if the file cannot be read, `decodeCSVError` if it is not UTF-8.
  private func readCSVFile(from url: URL) throws -> String {
    // Security-scoped access for resources outside the app sandbox.
    let accessGranted = url.startAccessingSecurityScopedResource()
    defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }

    NSLog("Importing CSV: url=\(url) ")

    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch {
      NSLog("Error reading CSV in \(url): \(error.localizedDescription)")
      throw TranslationHelperError.readCSVError
    }

    guard var content = String(data: data, encoding: .utf8) else {
      NSLog("Error: The content could not be decoded as UTF-8 for \(url)")
      throw TranslationHelperError.decodeCSVError
    }

    // The export writes a UTF-8 BOM; remove it so the header row compares correctly.
    if content.unicodeScalars.first == "\u{FEFF}" {
      content = String(content.unicodeScalars.dropFirst())
    }
    return content
  }

  private struct ParsedCSV {
    var translations: [(translation: TKMTranslatedSubject, language: TranslationLanguage)] = []
    var malformedCount = 0
  }

  /// Parses and validates the CSV content.
  /// - Throws: `invalidHeader`, `emptyCSV` or `invalidLanguage` for file-level problems.
  ///   Rows with a wrong column count or an invalid value are counted in `malformedCount`.
  private func parseTranslations(from content: String) throws -> ParsedCSV {
    let rows = parseCSV(content)

    guard let header = rows.first else {
      throw TranslationHelperError.emptyCSV
    }
    guard header == Column.allCases.map(\.rawValue) else {
      throw TranslationHelperError.invalidHeader
    }

    let dataRows = rows.dropFirst()
    guard !dataRows.isEmpty else {
      throw TranslationHelperError.emptyCSV
    }

    var parsed = ParsedCSV()
    for row in dataRows {
      guard row.count == Column.allCases.count,
            let translation = makeTranslation(from: row)
      else {
        parsed.malformedCount += 1
        continue
      }

      guard let language = TranslationLanguage(rawValue: translation.targetLang) else {
        throw TranslationHelperError.invalidLanguage(code: translation.targetLang)
      }
      parsed.translations.append((translation, language))
    }

    NSLog("[Import] finished")
    return parsed
  }

  /// Builds a translation from a row with exactly one value per column.
  /// - Returns: nil if a value is invalid or a required column (subject ID, target language)
  ///   is empty.
  private func makeTranslation(from row: [String]) -> TKMTranslatedSubject? {
    var translation = TKMTranslatedSubject()
    for (column, value) in zip(Column.allCases, row) {
      guard apply(value, to: column, in: &translation) else { return nil }
    }
    guard translation.hasSubjectID, translation.hasTargetLang else { return nil }
    return translation
  }

  /// Applies a CSV value to the field of the given column. Empty values leave the field unset.
  /// - Returns: false if the value cannot be parsed for that column.
  private func apply(_ value: String,
                     to column: Column,
                     in translation: inout TKMTranslatedSubject) -> Bool {
    guard !value.isEmpty else { return true }
    let trimmed = value.trimmingCharacters(in: .whitespaces)

    switch column {
    case .subjectID:
      guard let number = Int64(trimmed) else { return false }
      translation.subjectID = number
    case .targetLang:
      translation.targetLang = value
    case .originalHash:
      translation.originalHash = value
    case .radicalMnemonic:
      translation.radicalMnemonic = value
    case .radicalDeprecatedMnemonic:
      translation.radicalDeprecatedMnemonic = value
    case .kanjiMeaningMnemonic:
      translation.kanjiMeaningMnemonic = value
    case .kanjiMeaningHint:
      translation.kanjiMeaningHint = value
    case .kanjiReadingMnemonic:
      translation.kanjiReadingMnemonic = value
    case .kanjiReadingHint:
      translation.kanjiReadingHint = value
    case .vocabularyMeaningExplanation:
      translation.vocabularyMeaningExplanation = value
    case .vocabularyReadingExplanation:
      translation.vocabularyReadingExplanation = value
    case .vocabularySentenceEnglish:
      translation.vocabularySentenceEnglish = splitSentences(value)
    case .readingMnemonicUsesEnglish:
      guard let flag = parseBool(trimmed) else { return false }
      translation.readingMnemonicUsesEnglish = flag
    case .readingExplanationUsesEnglish:
      guard let flag = parseBool(trimmed) else { return false }
      translation.readingExplanationUsesEnglish = flag
    case .createdAt:
      guard let number = Int32(trimmed) else { return false }
      translation.createdAt = number
    case .updatedAt:
      guard let number = Int32(trimmed) else { return false }
      translation.updatedAt = number
    case .translationVersion:
      guard let number = Int32(trimmed) else { return false }
      translation.translationVersion = number
    }
    return true
  }

  private func parseBool(_ text: String) -> Bool? {
    switch text.lowercased() {
    case "true": return true
    case "false": return false
    default: return nil
    }
  }

  /// Splits the contents of a whole CSV file into rows of fields.
  /// Quoted fields may contain delimiters, escaped quotes ("") and line breaks.
  /// Blank lines are ignored.
  private func parseCSV(_ content: String) -> [[String]] {
    var rows: [[String]] = []
    var fields: [String] = []
    var current = ""
    var insideQuotes = false
    var iterator = content.makeIterator()

    func finishRow() {
      fields.append(current)
      current = ""
      if !(fields.count == 1 && fields[0].isEmpty) {
        rows.append(fields)
      }
      fields = []
    }

    while let char = iterator.next() {
      if char == "\"" {
        if insideQuotes {
          // Check whether the next character is also a quote (escaped quote "").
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
      } else if char == csvDelimiter, !insideQuotes {
        fields.append(current)
        current = ""
      } else if char.isNewline, !insideQuotes {
        finishRow()
      } else {
        current.append(char)
      }
    }
    finishRow()

    return rows
  }

  // MARK: - Sentence list encoding

  private func joinSentences(_ sentences: [String]) -> String {
    sentences
      .map { sentence in
        sentence
          .replacingOccurrences(of: "\\", with: "\\\\")
          .replacingOccurrences(of: "|", with: "\\|")
      }
      .joined(separator: sentenceSeparator)
  }

  private func splitSentences(_ text: String) -> [String] {
    let chars = Array(text)
    let separator = Array(sentenceSeparator)
    var sentences: [String] = []
    var current = ""
    var index = 0

    while index < chars.count {
      let char = chars[index]
      if char == "\\", index + 1 < chars.count,
         chars[index + 1] == "\\" || chars[index + 1] == "|" {
        current.append(chars[index + 1])
        index += 2
      } else if index + separator.count <= chars.count,
                Array(chars[index ..< index + separator.count]) == separator {
        sentences.append(current)
        current = ""
        index += separator.count
      } else {
        current.append(char)
        index += 1
      }
    }

    sentences.append(current)
    return sentences
  }

  // MARK: - Export

  func exportTranslationsToCSV() throws -> URL {
    let translations = services.localCachingClient.getTranslations()
    guard !translations.isEmpty else {
      throw TranslationHelperError.noTranslations
    }

    let csv = buildCSV(translations: translations)
    guard !csv.isEmpty else {
      throw TranslationHelperError.createCSVError
    }

    let url = LocalCachingClient.translationsCsv()
    do {
      try csv.write(to: url, atomically: true, encoding: .utf8)
    } catch {
      throw TranslationHelperError.writeCSVError
    }
    return url
  }

  private enum CSVCell {
    case quotedString(String?)
    case int64(Int64?)
    case int32(Int32?)
    case bool(Bool?)

    func formatted() -> String {
      switch self {
      case let .quotedString(value):
        return quoteAlways(value ?? "")
      case let .int64(value):
        return value.map(String.init) ?? ""
      case let .int32(value):
        return value.map(String.init) ?? ""
      case let .bool(value):
        return value.map(String.init) ?? ""
      }
    }

    private func quoteAlways(_ text: String) -> String {
      let escaped = text.replacingOccurrences(of: "\"", with: "\"\"")
      return "\"\(escaped)\""
    }
  }

  private func cell(for column: Column, in item: TKMTranslatedSubject) -> CSVCell {
    switch column {
    case .subjectID:
      return .int64(item.hasSubjectID ? item.subjectID : nil)
    case .targetLang:
      return .quotedString(item.hasTargetLang ? item.targetLang : nil)
    case .originalHash:
      return .quotedString(item.hasOriginalHash ? item.originalHash : nil)
    case .radicalMnemonic:
      return .quotedString(item.hasRadicalMnemonic ? item.radicalMnemonic : nil)
    case .radicalDeprecatedMnemonic:
      return .quotedString(item.hasRadicalDeprecatedMnemonic ? item.radicalDeprecatedMnemonic : nil)
    case .kanjiMeaningMnemonic:
      return .quotedString(item.hasKanjiMeaningMnemonic ? item.kanjiMeaningMnemonic : nil)
    case .kanjiMeaningHint:
      return .quotedString(item.hasKanjiMeaningHint ? item.kanjiMeaningHint : nil)
    case .kanjiReadingMnemonic:
      return .quotedString(item.hasKanjiReadingMnemonic ? item.kanjiReadingMnemonic : nil)
    case .kanjiReadingHint:
      return .quotedString(item.hasKanjiReadingHint ? item.kanjiReadingHint : nil)
    case .vocabularyMeaningExplanation:
      return .quotedString(item.hasVocabularyMeaningExplanation
        ? item.vocabularyMeaningExplanation : nil)
    case .vocabularyReadingExplanation:
      return .quotedString(item.hasVocabularyReadingExplanation
        ? item.vocabularyReadingExplanation : nil)
    case .vocabularySentenceEnglish:
      return .quotedString(joinSentences(item.vocabularySentenceEnglish))
    case .readingMnemonicUsesEnglish:
      return .bool(item.hasReadingMnemonicUsesEnglish ? item.readingMnemonicUsesEnglish : nil)
    case .readingExplanationUsesEnglish:
      return .bool(item.hasReadingExplanationUsesEnglish ? item.readingExplanationUsesEnglish : nil)
    case .createdAt:
      return .int32(item.hasCreatedAt ? item.createdAt : nil)
    case .updatedAt:
      return .int32(item.hasUpdatedAt ? item.updatedAt : nil)
    case .translationVersion:
      return .int32(item.hasTranslationVersion ? item.translationVersion : nil)
    }
  }

  /// Builds the CSV text: quoted header row followed by one row per translation, prefixed
  /// with a UTF-8 BOM so spreadsheet applications detect the encoding.
  private func buildCSV(translations: [TKMTranslatedSubject]) -> String {
    let headerRow = Column.allCases.map { CSVCell.quotedString($0.rawValue).formatted() }
    let dataRows = translations.map { item in
      Column.allCases.map { cell(for: $0, in: item).formatted() }
    }

    let csv = ([headerRow] + dataRows)
      .map { $0.joined(separator: String(csvDelimiter)) }
      .joined(separator: "\n")
    return "\u{FEFF}" + csv
  }
}
