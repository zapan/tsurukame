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

import FMDB
import Foundation
import PromiseKit
import WaniKaniAPI

extension LocalCachingClient {
  // MARK: - Translation Getters

  /// Get translation for a specific subject and language
  func getTranslation(subjectId: Int64, targetLang: TranslationLanguage) -> TKMTranslatedSubject? {
    databaseQueue.inDatabase { db in
      let cursor = db.query("SELECT pb FROM translations WHERE subject_id = ? AND target_lang = ?",
                            args: [subjectId, targetLang.rawValue])
      if cursor.next() {
        return cursor.proto(forColumnIndex: 0)
      }
      return nil
    }
  }

  /// Get a subject with translation applied if available and enabled
  /// This is the main method to use throughout the app
  func getSubjectWithTranslation(id: Int64) -> TKMSubject? {
    // If translations are disabled, just return the original
    guard Settings.translationsEnabled else {
      return getSubject(id: id)
    }
    // Get the original subject
    guard let original = getSubject(id: id) else {
      return nil
    }
    return translateSubject(original: original)
  }

  func getSubjectWithTranslation(japanese: String, type: TKMSubject.TypeEnum) -> TKMSubject? {
    // If translations are disabled, just return the original
    guard Settings.translationsEnabled else {
      return getSubject(japanese: japanese, type: type)
    }
    // Get the original subject
    guard let original = getSubject(japanese: japanese, type: type) else {
      return nil
    }
    return translateSubject(original: original)
  }

  func translateSubject(original: TKMSubject) -> TKMSubject {
    // If translations are disabled, just return the original
    guard Settings.translationsEnabled else {
      return original
    }

    // Try to get translation
    guard let translation = getTranslation(subjectId: original.id,
                                           targetLang: Settings.translationLanguage) else {
      // No translation available, return original
      return original
    }

    // Verify the translation is still valid (content hasn't changed)
    if translation.originalHash != TranslationContent.hash(subject: original) {
      // Content has changed, translation is outdated. Esta ruta es de solo lectura: no se borra
      // nada.
      // Se pide la retraducción en segundo plano y la traducción actual se sustituye cuando la
      // nueva esté lista (saveTranslation hace REPLACE). Mientras tanto se devuelve el original.
      NSLog("[TR] Translation outdated for subject \(original.id), requesting re-translation")
      NotificationCenter.default.post(name: .translationOutdated, object: nil,
                                      userInfo: ["subjectId": original.id])
      return original
    }

    // Merge original with translation
    return mergeSubjectWithTranslation(original: original, translation: translation)
  }

  // MARK: - Translation Storage

  /// Save a translation to the database
  func saveTranslation(translation: TKMTranslatedSubject) {
    databaseQueue.inTransaction { db in
      do {
        let pbData = try translation.serializedData()
        db.mustExecuteUpdate("""
                             REPLACE INTO translations
                               (subject_id, target_lang, original_hash, pb, created_at, updated_at)
                             VALUES (?, ?, ?, ?, ?, ?)
                             """,
                             args: [
                               translation.subjectID,
                               translation.targetLang,
                               translation.originalHash,
                               pbData,
                               translation.createdAt,
                               translation.updatedAt,
                             ])
      } catch {
        NSLog("[TR] Error saving translation for subject \(translation.subjectID): \(error)")
      }
    }
  }

  /// Delete translation for a specific subject and language
  func markForRetranslation(subjectId: Int64, targetLang: TranslationLanguage) {
    databaseQueue.inTransaction { db in
      db.mustExecuteUpdate("DELETE FROM translations WHERE subject_id = ? AND target_lang = ?",
                           args: [subjectId, targetLang.rawValue])
    }
  }

  /// Delete all translations for a specific language
  func clearTranslations(targetLang: TranslationLanguage) {
    databaseQueue.inTransaction { db in
      db.mustExecuteUpdate("DELETE FROM translations WHERE target_lang = ?",
                           args: [targetLang.rawValue])
    }
  }

  /// Delete all translations (all languages)
  func clearAllTranslations() {
    databaseQueue.inTransaction { db in
      db.mustExecuteUpdate("DELETE FROM translations")
    }
  }

  // MARK: - Translation Progress

  /// Get subjects that need translation
  func getUntranslatedSubjects(targetLang: TranslationLanguage,
                               limit: Int = 100,
                               maxLevel: Int32? = nil) -> [TKMSubject] {
    databaseQueue.inDatabase { db in
      var query = """
        SELECT s.pb
        FROM subjects s
        LEFT JOIN translations t
          ON s.id = t.subject_id AND t.target_lang = ?
        WHERE t.id IS NULL
      """

      var args: [Any] = [targetLang.rawValue]

      if let maxLevel = maxLevel {
        query += " AND s.level <= ?"
        args.append(maxLevel)
      }

      query += " ORDER BY s.level, s.id LIMIT ?"
      args.append(limit)

      let cursor = db.query(query, args: args)

      var results = [TKMSubject]()
      while cursor.next() {
        if let subject: TKMSubject = cursor.proto(forColumnIndex: 0) {
          results.append(subject)
        }
      }
      return results
    }
  }

  /// Get subjects that have outdated translations (hash doesn't match).
  /// Recorre TODAS las traducciones del idioma y se detiene al reunir `limit`. Antes solo miraba
  /// las
  /// primeras `limit * 2` filas sin ORDER BY, así que las desactualizadas fuera de esas filas nunca
  /// se detectaban. Se ordena por nivel para retraducir antes lo más cercano al usuario.
  func getOutdatedTranslations(targetLang: TranslationLanguage, limit: Int = 100) -> [Int64] {
    databaseQueue.inDatabase { db in
      let cursor = db.query("""
                            SELECT t.subject_id, t.original_hash, s.pb
                            FROM translations t
                            JOIN subjects s ON t.subject_id = s.id
                            WHERE t.target_lang = ?
                            ORDER BY s.level, s.id
                            """,
                            args: [targetLang.rawValue])

      var outdated: [Int64] = []

      while outdated.count < limit, cursor.next() {
        let subjectId = cursor.longLongInt(forColumnIndex: 0)
        let storedHash = cursor.string(forColumnIndex: 1) ?? ""

        if let subject: TKMSubject = cursor.proto(forColumnIndex: 2) {
          if storedHash != TranslationContent.hash(subject: subject) {
            outdated.append(subjectId)
          }
        }
      }

      return outdated
    }
  }

  /// Get translation progress statistics
  func getTranslationProgress(targetLang: TranslationLanguage? = nil)
    -> (total: Int, translated: Int) {
    let lang = targetLang ?? Settings.translationLanguage

    return databaseQueue.inDatabase { db in
      let totalCursor = db.query("SELECT COUNT(*) FROM subjects")
      let total = totalCursor.next() ? Int(totalCursor.int(forColumnIndex: 0)) : 0

      let translatedCursor = db.query("SELECT COUNT(*) FROM translations WHERE target_lang = ?",
                                      args: [lang.rawValue])
      let translated = translatedCursor.next() ? Int(translatedCursor.int(forColumnIndex: 0)) : 0

      return (total, translated)
    }
  }

  // MARK: - Helper Methods

  private func mergeSubjectWithTranslation(original: TKMSubject,
                                           translation: TKMTranslatedSubject) -> TKMSubject {
    SubjectField.merge(translation, into: original)
  }
}
