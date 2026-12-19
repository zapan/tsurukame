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
import ZIPFoundation

enum ExportFormat {
  case csv
  case zip
}

enum CSVZipError: LocalizedError {
  case csvNotFoundInArchive
  case multipleCSVsFound([URL])

  var errorDescription: String {
    switch self {
    case .csvNotFoundInArchive:
      return "No .csv files were found in the ZIP file."
    case let .multipleCSVsFound(urls):
      return "Multiple CSV files were found in the ZIP file (\(urls.count)). Please select one explicitly."
    }
  }
}

struct CSVZipService {
  private let fileManager = FileManager.default

  func export(csvURL: URL, format: ExportFormat) throws -> URL {
    let workDir = fileManager.temporaryDirectory
      .appendingPathComponent("csv-export-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)

    switch format {
    case .csv:
      return csvURL
    case .zip:
      let zipURL = workDir
        .appendingPathComponent(csvURL.deletingPathExtension().lastPathComponent + ".zip")
      try fileManager.zipItem(at: csvURL, to: zipURL, shouldKeepParent: false,
                              compressionMethod: .deflate)
      return zipURL
    }
  }

  func importFile(at sourceURL: URL) throws -> URL {
    let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
    defer {
      if didStartAccess { sourceURL.stopAccessingSecurityScopedResource() }
    }

    let isZip = sourceURL.pathExtension.lowercased() == "zip"
      ||
      (try? sourceURL.resourceValues(forKeys: [.contentTypeKey]).contentType?
        .conforms(to: .zip)) ==
      true

    guard isZip else {
      return sourceURL
    }

    let extractDir = fileManager.temporaryDirectory
      .appendingPathComponent("csv-import-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: extractDir, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: extractDir) }

    try fileManager.unzipItem(at: sourceURL, to: extractDir)

    let csvFiles = try findCSVFiles(in: extractDir)
    guard let targetCSV = csvFiles.first else {
      throw CSVZipError.csvNotFoundInArchive
    }
    if csvFiles.count > 1 {
      throw CSVZipError.multipleCSVsFound(csvFiles)
    }

    // Sacamos el CSV de `extractDir` antes de que el defer borre la carpeta
    let outputURL = fileManager.temporaryDirectory
      .appendingPathComponent("csv-extracted-\(UUID().uuidString)-\(targetCSV.lastPathComponent)")
    try fileManager.copyItem(at: targetCSV, to: outputURL)

    return outputURL
  }

  private func findCSVFiles(in directory: URL) throws -> [URL] {
    guard let enumerator = fileManager.enumerator(at: directory,
                                                  includingPropertiesForKeys: [.isRegularFileKey],
                                                  options: [.skipsHiddenFiles]) else { return [] }

    var results: [URL] = []
    for case let fileURL as URL in enumerator {
      let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
      if values.isRegularFile == true, fileURL.pathExtension.lowercased() == "csv" {
        results.append(fileURL)
      }
    }
    return results
  }
}

/// Delimiter used for every CSV read and written by `TranslationHelper`.
private let csvDelimiter: Character = ";"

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

/// Reads and writes translations as CSV files. The mapping between CSV columns and
/// `TKMTranslatedSubject` fields lives in `TKMTranslatedSubject+CSV.swift`; this class handles
/// file access, CSV tokenizing and the import/export flow.
class TranslationHelper {
  private let services: TKMServices

  init(services: TKMServices) {
    self.services = services
  }

  func copyToTemporaryDirectory(sourceURL: URL) throws -> URL {
    let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
    defer {
      if didStartAccess {
        sourceURL.stopAccessingSecurityScopedResource()
      }
    }

    let fileManager = FileManager.default
    let tempURL = fileManager.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString)-\(sourceURL.lastPathComponent)")

    var coordinatorError: NSError?
    var copyError: Error?

    let coordinator = NSFileCoordinator(filePresenter: nil)
    coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges,
                           error: &coordinatorError) { coordinatedURL in
      do {
        if fileManager.fileExists(atPath: tempURL.path) {
          try fileManager.removeItem(at: tempURL)
        }
        try fileManager.copyItem(at: coordinatedURL, to: tempURL)
      } catch {
        copyError = error
      }
    }

    if let coordinatorError { throw coordinatorError }
    if let copyError { throw copyError }

    return tempURL
  }

  // MARK: - Import

  func importTranslationsFromCSV(sourceURL: URL) throws -> TranslationImportResult {
    NSLog("importTranslationsFromCSV \(sourceURL.path)")
    let tempURL = try copyToTemporaryDirectory(sourceURL: sourceURL)
    defer { try? FileManager.default.removeItem(at: tempURL) }

    NSLog("importTranslationsFromCSV \(tempURL.path)")
    guard FileManager.default.fileExists(atPath: tempURL.path) else {
      throw TranslationHelperError.fileNotFound(tempURL)
    }

    let csvURL = try CSVZipService().importFile(at: tempURL)
    let content = try readCSVFile(from: csvURL)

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
        changed.append(translation)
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
    guard header == TKMTranslatedSubject.csvHeaders else {
      throw TranslationHelperError.invalidHeader
    }

    let dataRows = rows.dropFirst()
    guard !dataRows.isEmpty else {
      throw TranslationHelperError.emptyCSV
    }

    var parsed = ParsedCSV()
    for row in dataRows {
      guard let translation = TKMTranslatedSubject(csvRow: row) else {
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

    let csvURL = LocalCachingClient.translationsCsv()
    do {
      try csv.write(to: csvURL, atomically: true, encoding: .utf8)
    } catch {
      throw TranslationHelperError.writeCSVError
    }

    do {
      return try CSVZipService().export(csvURL: csvURL, format: .zip)
    } catch {
      NSLog("exportTranslationsToCSV ZIP Error \(error), fallback to CSV \(csvURL)")
    }
    return csvURL
  }

  /// Builds the CSV text: quoted header row followed by one row per translation, prefixed
  /// with a UTF-8 BOM so spreadsheet applications detect the encoding.
  private func buildCSV(translations: [TKMTranslatedSubject]) -> String {
    let headerRow = TKMTranslatedSubject.csvHeaders.map {
      TKMTranslatedSubject.CSVCell.quotedString($0).formatted()
    }
    let dataRows = translations.map { item in
      item.csvCells().map { $0.formatted() }
    }

    let csv = ([headerRow] + dataRows)
      .map { $0.joined(separator: String(csvDelimiter)) }
      .joined(separator: "\n")
    return "\u{FEFF}" + csv
  }
}
