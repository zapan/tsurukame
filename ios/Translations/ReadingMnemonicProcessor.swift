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

/// Los mnemónicos de lectura juegan con la fonética del original (`<reading>shi</reading>`).
/// Al traducir, el proveedor puede romper ese juego. Este procesador lo detecta y, si se ha roto,
/// lo corrige anotando romaji + kana + palabra traducida.
/// No depende del proveedor.
enum ReadingMnemonicProcessor {
  struct Outcome {
    let text: String
    /// true si se ha tenido que aplicar el fallback anotado (la fonética se había roto).
    let usesEnglish: Bool
  }

  static func process(translated: String, reading: String) -> Outcome {
    let words = readingWords(in: translated)

    // Sin tags <reading> no hay fonética que preservar ni que corregir.
    guard !words.isEmpty else {
      return Outcome(text: translated, usesEnglish: false)
    }

    if preservesPhonetics(words: words, reading: reading) {
      return Outcome(text: translated, usesEnglish: false)
    }

    return Outcome(text: fixReadingTags(in: translated, reading: reading), usesEnglish: true)
  }

  /// Lectura (kana) contra la que se valida un mnemónico: la primaria del subject.
  /// Es el único punto que asume nombres de campos de `TKMSubject`; ajústalo aquí si difieren.
  static func phoneticReading(of subject: TKMSubject) -> String? {
    guard subject.hasKanji || subject.hasVocabulary else {
      return nil
    }
    let readings = subject.readings
    let primary = readings.first(where: { $0.isPrimary }) ?? readings.first
    return primary?.reading
  }

  // MARK: - Detection

  private static func readingWords(in text: String) -> [String] {
    let pattern = "<reading>([^<]+)</reading>"
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
      return []
    }

    let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    return matches.compactMap { match in
      guard let wordRange = Range(match.range(at: 1), in: text) else { return nil }
      return String(text[wordRange])
    }
  }

  private static func preservesPhonetics(words: [String], reading: String) -> Bool {
    // Romanize the Japanese reading
    let readingPrefix = String(romanize(reading).prefix(2)).lowercased()

    // The translated word should start with the same sound
    for word in words {
      let wordPrefix = String(word.prefix(2)).lowercased()
      if !wordPrefix.starts(with: readingPrefix) {
        return false
      }
    }
    return true
  }

  // MARK: - Fix

  /// Replaces translated words with romaji and adds the translation in parentheses:
  /// `<reading>palabra</reading> (kana)` -> `<reading>romaji</reading> (kana) (palabra)`
  private static func fixReadingTags(in translatedText: String, reading: String) -> String {
    var result = translatedText
    let romanReading = romanize(reading)

    let pattern = "<reading>([^<]+)</reading>\\s*\\(([^)]+)\\)"
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
      return translatedText
    }

    let matches = regex.matches(in: translatedText,
                                range: NSRange(translatedText.startIndex..., in: translatedText))

    // Process in reverse order to not affect indices
    for match in matches.reversed() {
      guard let wordRange = Range(match.range(at: 1), in: translatedText),
            let fullRange = Range(match.range, in: translatedText) else { continue }

      let translatedWord = String(translatedText[wordRange])
      result.replaceSubrange(fullRange,
                             with: "<reading>\(romanReading)</reading> (\(reading)) (\(translatedWord))")
    }

    return result
  }

  // MARK: - Romanization

  static func romanize(_ japanese: String) -> String {
    // Simple romanization mapping for common kana
    // For a full implementation, you'd use a proper romanization library
    let kanaToRoman: [String: String] = [
      "あ": "a", "い": "i", "う": "u", "え": "e", "お": "o",
      "か": "ka", "き": "ki", "く": "ku", "け": "ke", "こ": "ko",
      "さ": "sa", "し": "shi", "す": "su", "せ": "se", "そ": "so",
      "た": "ta", "ち": "chi", "つ": "tsu", "て": "te", "と": "to",
      "な": "na", "に": "ni", "ぬ": "nu", "ね": "ne", "の": "no",
      "は": "ha", "ひ": "hi", "ふ": "fu", "へ": "he", "ほ": "ho",
      "ま": "ma", "み": "mi", "む": "mu", "め": "me", "も": "mo",
      "や": "ya", "ゆ": "yu", "よ": "yo",
      "ら": "ra", "り": "ri", "る": "ru", "れ": "re", "ろ": "ro",
      "わ": "wa", "を": "wo", "ん": "n",
      "が": "ga", "ぎ": "gi", "ぐ": "gu", "げ": "ge", "ご": "go",
      "ざ": "za", "じ": "ji", "ず": "zu", "ぜ": "ze", "ぞ": "zo",
      "だ": "da", "ぢ": "ji", "づ": "zu", "で": "de", "ど": "do",
      "ば": "ba", "び": "bi", "ぶ": "bu", "べ": "be", "ぼ": "bo",
      "ぱ": "pa", "ぴ": "pi", "ぷ": "pu", "ぺ": "pe", "ぽ": "po",
      // Katakana
      "ア": "a", "イ": "i", "ウ": "u", "エ": "e", "オ": "o",
      "カ": "ka", "キ": "ki", "ク": "ku", "ケ": "ke", "コ": "ko",
      "サ": "sa", "シ": "shi", "ス": "su", "セ": "se", "ソ": "so",
      "タ": "ta", "チ": "chi", "ツ": "tsu", "テ": "te", "ト": "to",
      "ナ": "na", "ニ": "ni", "ヌ": "nu", "ネ": "ne", "ノ": "no",
      "ハ": "ha", "ヒ": "hi", "フ": "fu", "ヘ": "he", "ホ": "ho",
      "マ": "ma", "ミ": "mi", "ム": "mu", "メ": "me", "モ": "mo",
      "ヤ": "ya", "ユ": "yu", "ヨ": "yo",
      "ラ": "ra", "リ": "ri", "ル": "ru", "レ": "re", "ロ": "ro",
      "ワ": "wa", "ヲ": "wo", "ン": "n",
    ]

    var result = ""
    for char in japanese {
      if let roman = kanaToRoman[String(char)] {
        result += roman
      } else {
        result += String(char)
      }
    }

    return result
  }
}
