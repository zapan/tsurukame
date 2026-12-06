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

import CommonCrypto
import Foundation
import WaniKaniAPI

/// Un campo traducible de un `TKMSubject`. Es el ÚNICO sitio que conoce la correspondencia entre
/// `TKMSubject` y `TKMTranslatedSubject`: la extracción de textos, el guardado de la traducción, el
/// hash de contenido y el merge de lectura salen todos de aquí.
enum SubjectField: Hashable {
  case radicalMnemonic
  case radicalDeprecatedMnemonic
  case kanjiMeaningMnemonic
  case kanjiMeaningHint
  case kanjiReadingMnemonic
  case kanjiReadingHint
  case vocabMeaningExplanation
  case vocabReadingExplanation
  case vocabSentence(Int)

  // MARK: - Enumeration

  /// Todos los campos que tiene el subject según su tipo, vacíos o no.
  /// OJO: el orden es el del hash de contenido guardado en BD; no cambiarlo.
  static func all(for subject: TKMSubject) -> [SubjectField] {
    var fields: [SubjectField] = []

    if subject.hasRadical {
      fields += [.radicalMnemonic, .radicalDeprecatedMnemonic]
    }
    if subject.hasKanji {
      fields += [.kanjiMeaningMnemonic, .kanjiMeaningHint, .kanjiReadingMnemonic, .kanjiReadingHint]
    }
    if subject.hasVocabulary {
      fields += [.vocabMeaningExplanation, .vocabReadingExplanation]
      fields += (0 ..< subject.vocabulary.sentences.count).map { .vocabSentence($0) }
    }

    return fields
  }

  /// Campos con texto de origen no vacío, junto con ese texto. Son los que se envían a traducir.
  static func fields(of subject: TKMSubject) -> [(field: SubjectField, text: String)] {
    all(for: subject).compactMap { field in
      let text = field.sourceText(in: subject)
      return text.isEmpty ? nil : (field, text)
    }
  }

  // MARK: - Source (TKMSubject)

  func sourceText(in subject: TKMSubject) -> String {
    switch self {
    case .radicalMnemonic: return subject.radical.mnemonic
    case .radicalDeprecatedMnemonic: return subject.radical.deprecatedMnemonic
    case .kanjiMeaningMnemonic: return subject.kanji.meaningMnemonic
    case .kanjiMeaningHint: return subject.kanji.meaningHint
    case .kanjiReadingMnemonic: return subject.kanji.readingMnemonic
    case .kanjiReadingHint: return subject.kanji.readingHint
    case .vocabMeaningExplanation: return subject.vocabulary.meaningExplanation
    case .vocabReadingExplanation: return subject.vocabulary.readingExplanation
    case let .vocabSentence(index):
      let sentences = subject.vocabulary.sentences
      return index < sentences.count ? sentences[index].english : ""
    }
  }

  /// Escribe `text` en el campo equivalente de un subject (usado al mezclar traducción y original).
  func setText(_ text: String, in subject: inout TKMSubject) {
    switch self {
    case .radicalMnemonic: subject.radical.mnemonic = text
    case .radicalDeprecatedMnemonic: subject.radical.deprecatedMnemonic = text
    case .kanjiMeaningMnemonic: subject.kanji.meaningMnemonic = text
    case .kanjiMeaningHint: subject.kanji.meaningHint = text
    case .kanjiReadingMnemonic: subject.kanji.readingMnemonic = text
    case .kanjiReadingHint: subject.kanji.readingHint = text
    case .vocabMeaningExplanation: subject.vocabulary.meaningExplanation = text
    case .vocabReadingExplanation: subject.vocabulary.readingExplanation = text
    case let .vocabSentence(index):
      if index < subject.vocabulary.sentences.count {
        subject.vocabulary.sentences[index].english = text
      }
    }
  }

  // MARK: - Translation (TKMTranslatedSubject)

  func translatedText(in translation: TKMTranslatedSubject) -> String {
    switch self {
    case .radicalMnemonic: return translation.radicalMnemonic
    case .radicalDeprecatedMnemonic: return translation.radicalDeprecatedMnemonic
    case .kanjiMeaningMnemonic: return translation.kanjiMeaningMnemonic
    case .kanjiMeaningHint: return translation.kanjiMeaningHint
    case .kanjiReadingMnemonic: return translation.kanjiReadingMnemonic
    case .kanjiReadingHint: return translation.kanjiReadingHint
    case .vocabMeaningExplanation: return translation.vocabularyMeaningExplanation
    case .vocabReadingExplanation: return translation.vocabularyReadingExplanation
    case let .vocabSentence(index):
      let sentences = translation.vocabularySentenceEnglish
      return index < sentences.count ? sentences[index] : ""
    }
  }

  func setTranslatedText(_ text: String, in translation: inout TKMTranslatedSubject,
                         sentenceCount: Int) {
    switch self {
    case .radicalMnemonic: translation.radicalMnemonic = text
    case .radicalDeprecatedMnemonic: translation.radicalDeprecatedMnemonic = text
    case .kanjiMeaningMnemonic: translation.kanjiMeaningMnemonic = text
    case .kanjiMeaningHint: translation.kanjiMeaningHint = text
    case .kanjiReadingMnemonic: translation.kanjiReadingMnemonic = text
    case .kanjiReadingHint: translation.kanjiReadingHint = text
    case .vocabMeaningExplanation: translation.vocabularyMeaningExplanation = text
    case .vocabReadingExplanation: translation.vocabularyReadingExplanation = text
    case let .vocabSentence(index):
      if translation.vocabularySentenceEnglish.count != sentenceCount {
        translation.vocabularySentenceEnglish = Array(repeating: "", count: sentenceCount)
      }
      if index < translation.vocabularySentenceEnglish.count {
        translation.vocabularySentenceEnglish[index] = text
      }
    }
  }

  // MARK: - Merge

  /// Devuelve `original` con los campos traducidos aplicados (solo los que tienen traducción).
  static func merge(_ translation: TKMTranslatedSubject, into original: TKMSubject) -> TKMSubject {
    var merged = original

    // Las frases solo se aplican si la traducción tiene exactamente una por frase original.
    let sentencesMatch = translation.vocabularySentenceEnglish.count
      == original.vocabulary.sentences.count

    for field in all(for: original) {
      if case .vocabSentence = field, !sentencesMatch {
        continue
      }
      let text = field.translatedText(in: translation)
      guard !text.isEmpty else { continue }
      field.setText(text, in: &merged)
    }

    return merged
  }
}

// MARK: - Content hash / metadata

enum TranslationContent {
  /// Hash del contenido traducible. Sirve para detectar que WaniKani ha cambiado el texto y hay que
  /// retraducir. Es independiente del proveedor.
  static func hash(subject: TKMSubject) -> String {
    SubjectField.all(for: subject).map { $0.sourceText(in: subject) }.joined().md5()
  }

  /// `TKMTranslatedSubject` vacío con los metadatos rellenos.
  static func makeTranslated(for subject: TKMSubject,
                             targetLang: TranslationLanguage) -> TKMTranslatedSubject {
    var result = TKMTranslatedSubject()
    result.subjectID = subject.id
    result.targetLang = targetLang.rawValue
    result.originalHash = hash(subject: subject)
    let now = Int32(Date().timeIntervalSince1970)
    result.createdAt = now
    result.updatedAt = now
    result.translationVersion = 1
    return result
  }
}

// MARK: - Limits

extension TranslationLimits {
  /// Lo que ocuparía un subject completo en una petición.
  func cost(of subject: TKMSubject) -> (texts: Int, payload: Int) {
    let texts = SubjectField.fields(of: subject).map { $0.text }
    return (texts.count, texts.reduce(0) { $0 + payloadCost($1) })
  }
}

// MARK: - String Extensions

extension String {
  func md5() -> String {
    guard let data = data(using: .utf8) else { return "" }
    var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))

    data.withUnsafeBytes { bytes in
      _ = CC_MD5(bytes.baseAddress, CC_LONG(data.count), &digest)
    }

    return digest.map { String(format: "%02hhx", $0) }.joined()
  }
}
