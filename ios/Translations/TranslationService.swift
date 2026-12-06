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
import PromiseKit
import WaniKaniAPI

enum TranslationStrategy {
  case direct // Direct translation by the provider (works well)
  case fallbackAnnotated // Original + translation annotation (phonetics broken)
}

struct TranslationResult {
  let text: String
  let strategy: TranslationStrategy
  let usesEnglish: Bool // true if fallback was used
}

/// Traduce textos y subjects con el proveedor que se le inyecta. No sabe nada de HTTP, de DeepL ni
/// de
/// colas: la planificación en segundo plano vive en `OfflineTranslation`.
///
/// Debe haber una instancia por proveedor configurado, porque el rate limiter es estado compartido.
final class TranslationService {
  let provider: TranslationProvider
  private let rateLimiter: AdaptiveRateLimiter

  init(provider: TranslationProvider) {
    self.provider = provider
    rateLimiter = AdaptiveRateLimiter(policy: provider.rateLimit)
  }

  // MARK: - Texts

  /// Translate a single text
  func translate(text: String, targetLang: TranslationLanguage,
                 format: TextFormat = .html) -> Promise<String> {
    guard !text.isEmpty else {
      return Promise(error: TranslationError.emptyText)
    }

    return translateBatch(texts: [text], targetLang: targetLang, format: format).map { results in
      guard let first = results.first else {
        throw TranslationError.invalidResponse
      }
      return first
    }
  }

  /// Translate several texts in one request. Empty texts are skipped and returned as "" in place.
  /// The caller is responsible for respecting `provider.limits`.
  func translateBatch(texts: [String], targetLang: TranslationLanguage,
                      format: TextFormat = .html) -> Promise<[String]> {
    let nonEmptyIndices = texts.indices.filter { !texts[$0].isEmpty }
    guard !nonEmptyIndices.isEmpty else {
      return Promise.value(Array(repeating: "", count: texts.count))
    }

    let charCount = nonEmptyIndices.reduce(0) { $0 + texts[$1].count }
    NSLog("[TR:API] 📤 Batch: \(nonEmptyIndices.count) texts, \(charCount) chars")

    return send(nonEmptyIndices.map { texts[$0] }, to: targetLang, format: format)
      .map { translated in
        var result = Array(repeating: "", count: texts.count)
        for (position, originalIndex) in nonEmptyIndices.enumerated() {
          guard position < translated.count else { break }
          result[originalIndex] = translated[position]
        }
        return result
      }
  }

  /// Translate text while preserving WaniKani markup tags (placeholders, provider-independent)
  func translateWithMarkup(text: String, targetLang: TranslationLanguage) -> Promise<String> {
    guard !text.isEmpty else {
      return Promise(error: TranslationError.emptyText)
    }

    let (plainText, tagMap) = MarkupPreserver.extract(from: text)

    return translate(text: plainText, targetLang: targetLang).map { translated in
      MarkupPreserver.restore(in: translated, using: tagMap)
    }
  }

  /// Translate a reading mnemonic with phonetic preservation check
  func translateReadingMnemonic(text: String,
                                reading: String,
                                targetLang: TranslationLanguage) -> Promise<TranslationResult> {
    guard !text.isEmpty else {
      return Promise(error: TranslationError.emptyText)
    }

    return translateWithMarkup(text: text, targetLang: targetLang).map { translated in
      let outcome = ReadingMnemonicProcessor.process(translated: translated, reading: reading)
      return TranslationResult(text: outcome.text,
                               strategy: outcome.usesEnglish ? .fallbackAnnotated : .direct,
                               usesEnglish: outcome.usesEnglish)
    }
  }

  // MARK: - Subjects

  /// Translate a single subject completely.
  func translateSubject(subject: TKMSubject,
                        targetLang: TranslationLanguage) -> Promise<TKMTranslatedSubject> {
    translateSubjects([subject], targetLang: targetLang).map { results in
      guard let first = results.first else {
        throw TranslationError.invalidResponse
      }
      return first
    }
  }

  /// Translate whole subjects. The unit is the `TKMTranslatedSubject`: a subject's fields are never
  /// split across requests. Normally the caller passes subjects that fit one request
  /// (`provider.limits`); if they don't, they are split here, sequentially, at subject boundaries.
  func translateSubjects(_ subjects: [TKMSubject],
                         targetLang: TranslationLanguage) -> Promise<[TKMTranslatedSubject]> {
    guard !subjects.isEmpty else {
      return Promise.value([])
    }

    var chain = Promise<[TKMTranslatedSubject]>.value([])
    for group in partition(subjects) {
      chain = chain.then { done in
        self.translateGroup(group, targetLang: targetLang).map { done + $0 }
      }
    }
    return chain
  }

  /// Splits subjects into groups that each fit one request, never splitting a subject.
  private func partition(_ subjects: [TKMSubject]) -> [[TKMSubject]] {
    let limits = provider.limits
    var groups: [[TKMSubject]] = []
    var current: [TKMSubject] = []
    var currentTexts = 0
    var currentPayload = 0

    for subject in subjects {
      let cost = limits.cost(of: subject)
      let exceeds = currentTexts + cost.texts > limits.maxTexts
        || currentPayload + cost.payload > limits.maxPayload
      if !current.isEmpty, exceeds {
        groups.append(current)
        current = []
        currentTexts = 0
        currentPayload = 0
      }
      current.append(subject)
      currentTexts += cost.texts
      currentPayload += cost.payload
    }

    if !current.isEmpty {
      groups.append(current)
    }
    return groups
  }

  /// One request for a group of subjects that fits the limits.
  private func translateGroup(_ subjects: [TKMSubject],
                              targetLang: TranslationLanguage) -> Promise<[TKMTranslatedSubject]> {
    let base = subjects.map { TranslationContent.makeTranslated(for: $0, targetLang: targetLang) }

    var slots: [(subjectIndex: Int, field: SubjectField)] = []
    var texts: [String] = []
    for (index, subject) in subjects.enumerated() {
      for (field, text) in SubjectField.fields(of: subject) {
        slots.append((index, field))
        texts.append(text)
      }
    }

    guard !texts.isEmpty else {
      NSLog("[TR:Subject] ⚠️  No texts to translate for \(subjects.count) subject(s)")
      return Promise.value(base)
    }

    NSLog("[TR:Subject] 📊 \(subjects.count) subject(s), \(texts.count) texts in a single request")

    return send(texts, to: targetLang, format: .html).map { translatedTexts in
      guard translatedTexts.count == slots.count else {
        throw TranslationError.invalidResponse
      }

      var results = base
      for (slot, text) in zip(slots, translatedTexts) {
        slot.field.setTranslatedText(text, in: &results[slot.subjectIndex],
                                     sentenceCount: subjects[slot.subjectIndex].vocabulary.sentences
                                       .count)
      }

      for index in results.indices {
        TranslationService.applyPhoneticCheck(subject: subjects[index], to: &results[index])
      }
      return results
    }
  }

  /// Checks that reading mnemonics kept their phonetics; if not, rewrites them and flags the
  /// translation (`readingMnemonicUsesEnglish` / `readingExplanationUsesEnglish`).
  private static func applyPhoneticCheck(subject: TKMSubject,
                                         to result: inout TKMTranslatedSubject) {
    guard let reading = ReadingMnemonicProcessor.phoneticReading(of: subject) else {
      return
    }

    if subject.hasKanji, !result.kanjiReadingMnemonic.isEmpty {
      let outcome = ReadingMnemonicProcessor.process(translated: result.kanjiReadingMnemonic,
                                                     reading: reading)
      result.kanjiReadingMnemonic = outcome.text
      result.readingMnemonicUsesEnglish = outcome.usesEnglish
    }

    if subject.hasVocabulary, !result.vocabularyReadingExplanation.isEmpty {
      let outcome = ReadingMnemonicProcessor
        .process(translated: result.vocabularyReadingExplanation,
                 reading: reading)
      result.vocabularyReadingExplanation = outcome.text
      result.readingExplanationUsesEnglish = outcome.usesEnglish
    }
  }

  // MARK: - Usage

  var supportsUsage: Bool {
    provider is UsageReportingProvider
  }

  /// Fetch current usage from the provider, if it exposes it.
  func fetchUsage() -> Promise<TranslationUsage> {
    guard let reporting = provider as? UsageReportingProvider else {
      return Promise(error: TranslationError.invalidResponse)
    }
    return reporting.fetchUsage()
  }

  // MARK: - Sending (rate limit + retry)

  /// Único punto de salida hacia el proveedor: espera el rate limit y reintenta si el proveedor
  /// responde `.rateLimited`.
  private func send(_ texts: [String], to targetLang: TranslationLanguage, format: TextFormat,
                    attempt: Int = 0) -> Promise<[String]> {
    guard provider.supports(targetLang) else {
      return Promise(error: TranslationError.languageNotSupported)
    }

    let request = TranslationRequest(texts: texts, targetLanguage: targetLang, format: format)

    return rateLimiter.wait().then { _ in
      self.provider.translate(request)
    }.map { response in
      response.texts
    }.recover { error -> Promise<[String]> in
      guard case let TranslationError.rateLimited(retryAfter) = error,
            attempt < self.rateLimiter.maxRetries else {
        throw error
      }

      NSLog("[TR:API] ⚠️  Rate limited by \(self.provider.name) - attempt \(attempt + 1)")
      let delay = self.rateLimiter.registerRateLimited(retryAfter: retryAfter)
      return after(seconds: delay).then {
        NSLog("[TR:RateLimit] 🔄 Retrying request...")
        return self.send(texts, to: targetLang, format: format, attempt: attempt + 1)
      }
    }
  }
}
