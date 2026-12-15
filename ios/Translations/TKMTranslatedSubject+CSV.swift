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

/// Separator used to join `vocabularySentenceEnglish` into a single CSV cell.
/// Backslashes and pipes inside a sentence are escaped with a backslash.
private let sentenceSeparator = " | "

// MARK: - CSV mapping

// Everything the CSV format knows about the fields of `TKMTranslatedSubject` lives in this
// file, so the generated protobuf file never needs to be edited.
extension TKMTranslatedSubject {
  /// Single source of truth for the CSV layout. The raw value is the header name (it matches
  /// the proto field name) and the declaration order is the column order.
  ///
  /// When a field is added to translations.proto, add a case here; the exhaustive switches
  /// below then point to every place that needs updating.
  enum CSVColumn: String, CaseIterable {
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

  /// A value ready to be written to a CSV file. Text is always quoted, numbers and booleans
  /// are written raw, and unset values become an empty cell.
  enum CSVCell {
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

  /// Header names, in column order.
  static var csvHeaders: [String] {
    CSVColumn.allCases.map(\.rawValue)
  }

  /// The values of this translation, one cell per column in `CSVColumn.allCases` order.
  func csvCells() -> [CSVCell] {
    CSVColumn.allCases.map { csvCell(for: $0) }
  }

  /// Creates a translation from a CSV row with exactly one (already unquoted) value per column.
  /// Empty values leave the field unset.
  /// - Returns: nil if the column count is wrong, a value cannot be parsed for its column, or
  ///   a required column (subject ID, target language) is empty.
  init?(csvRow: [String]) {
    guard csvRow.count == CSVColumn.allCases.count else { return nil }

    self.init()
    for (column, value) in zip(CSVColumn.allCases, csvRow) {
      guard setCSVValue(value, for: column) else { return nil }
    }
    guard hasSubjectID, hasTargetLang else { return nil }
  }

  // MARK: - Export

  private func csvCell(for column: CSVColumn) -> CSVCell {
    switch column {
    case .subjectID:
      return .int64(hasSubjectID ? subjectID : nil)
    case .targetLang:
      return .quotedString(hasTargetLang ? targetLang : nil)
    case .originalHash:
      return .quotedString(hasOriginalHash ? originalHash : nil)
    case .radicalMnemonic:
      return .quotedString(hasRadicalMnemonic ? radicalMnemonic : nil)
    case .radicalDeprecatedMnemonic:
      return .quotedString(hasRadicalDeprecatedMnemonic ? radicalDeprecatedMnemonic : nil)
    case .kanjiMeaningMnemonic:
      return .quotedString(hasKanjiMeaningMnemonic ? kanjiMeaningMnemonic : nil)
    case .kanjiMeaningHint:
      return .quotedString(hasKanjiMeaningHint ? kanjiMeaningHint : nil)
    case .kanjiReadingMnemonic:
      return .quotedString(hasKanjiReadingMnemonic ? kanjiReadingMnemonic : nil)
    case .kanjiReadingHint:
      return .quotedString(hasKanjiReadingHint ? kanjiReadingHint : nil)
    case .vocabularyMeaningExplanation:
      return .quotedString(hasVocabularyMeaningExplanation ? vocabularyMeaningExplanation : nil)
    case .vocabularyReadingExplanation:
      return .quotedString(hasVocabularyReadingExplanation ? vocabularyReadingExplanation : nil)
    case .vocabularySentenceEnglish:
      return .quotedString(joinSentences(vocabularySentenceEnglish))
    case .readingMnemonicUsesEnglish:
      return .bool(hasReadingMnemonicUsesEnglish ? readingMnemonicUsesEnglish : nil)
    case .readingExplanationUsesEnglish:
      return .bool(hasReadingExplanationUsesEnglish ? readingExplanationUsesEnglish : nil)
    case .createdAt:
      return .int32(hasCreatedAt ? createdAt : nil)
    case .updatedAt:
      return .int32(hasUpdatedAt ? updatedAt : nil)
    case .translationVersion:
      return .int32(hasTranslationVersion ? translationVersion : nil)
    }
  }

  // MARK: - Import

  /// Applies a CSV value to the field of the given column. Empty values leave the field unset.
  /// - Returns: false if the value cannot be parsed for that column.
  private mutating func setCSVValue(_ value: String, for column: CSVColumn) -> Bool {
    guard !value.isEmpty else { return true }
    let trimmed = value.trimmingCharacters(in: .whitespaces)

    switch column {
    case .subjectID:
      guard let number = Int64(trimmed) else { return false }
      subjectID = number
    case .targetLang:
      targetLang = value
    case .originalHash:
      originalHash = value
    case .radicalMnemonic:
      radicalMnemonic = value
    case .radicalDeprecatedMnemonic:
      radicalDeprecatedMnemonic = value
    case .kanjiMeaningMnemonic:
      kanjiMeaningMnemonic = value
    case .kanjiMeaningHint:
      kanjiMeaningHint = value
    case .kanjiReadingMnemonic:
      kanjiReadingMnemonic = value
    case .kanjiReadingHint:
      kanjiReadingHint = value
    case .vocabularyMeaningExplanation:
      vocabularyMeaningExplanation = value
    case .vocabularyReadingExplanation:
      vocabularyReadingExplanation = value
    case .vocabularySentenceEnglish:
      vocabularySentenceEnglish = splitSentences(value)
    case .readingMnemonicUsesEnglish:
      guard let flag = parseBool(trimmed) else { return false }
      readingMnemonicUsesEnglish = flag
    case .readingExplanationUsesEnglish:
      guard let flag = parseBool(trimmed) else { return false }
      readingExplanationUsesEnglish = flag
    case .createdAt:
      guard let number = Int32(trimmed) else { return false }
      createdAt = number
    case .updatedAt:
      guard let number = Int32(trimmed) else { return false }
      updatedAt = number
    case .translationVersion:
      guard let number = Int32(trimmed) else { return false }
      translationVersion = number
    }
    return true
  }
}

// MARK: - Cell encoding helpers

private func parseBool(_ text: String) -> Bool? {
  switch text.lowercased() {
  case "true": return true
  case "false": return false
  default: return nil
  }
}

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
    if char == "\\", index + 1 < chars.count, chars[index + 1] == "\\" || chars[index + 1] == "|" {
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
