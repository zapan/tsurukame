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

import WaniKaniAPI
import XCTest

final class TKMTranslatedSubjectCSVTest: XCTestCase {
  // MARK: - Proto / CSV layout

  /// Fails when a field is added to or removed from translations.proto without updating
  /// `TKMTranslatedSubject.CSVColumn`. Column order is not compared.
  func testCSVColumnsMatchProtoFields() throws {
    let protoFields = try protoFieldNames()
    XCTAssertFalse(protoFields.isEmpty, "No fields were parsed from translations.proto")

    let csvHeaders = TKMTranslatedSubject.csvHeaders
    XCTAssertEqual(csvHeaders.count, Set(csvHeaders).count, "Duplicate CSV headers")

    let missingInCSV = Set(protoFields).subtracting(csvHeaders)
    XCTAssertTrue(missingInCSV.isEmpty,
                  "Proto fields without a CSV column: \(missingInCSV.sorted())")

    let missingInProto = Set(csvHeaders).subtracting(protoFields)
    XCTAssertTrue(missingInProto.isEmpty,
                  "CSV columns without a proto field: \(missingInProto.sorted())")
  }

  // MARK: - Round trip

  /// Every field gets a distinct value, so a column mapped to the wrong field, or a field that
  /// is exported but not imported (or the other way round), makes the comparison fail.
  func testCSVRoundTripKeepsEveryField() throws {
    var original = TKMTranslatedSubject()
    original.subjectID = 1234
    original.targetLang = "ES"
    original.originalHash = "original hash"
    original.radicalMnemonic = "radical mnemonic"
    original.radicalDeprecatedMnemonic = "radical deprecated mnemonic"
    original.kanjiMeaningMnemonic = "kanji meaning mnemonic"
    original.kanjiMeaningHint = "kanji meaning hint"
    original.kanjiReadingMnemonic = "kanji reading mnemonic"
    original.kanjiReadingHint = "kanji reading hint"
    original.vocabularyMeaningExplanation = "vocabulary meaning explanation"
    original.vocabularyReadingExplanation = "vocabulary reading explanation"
    original.vocabularySentenceEnglish = ["first", "second | with pipe", "third \\ with backslash"]
    original.readingMnemonicUsesEnglish = true
    original.readingExplanationUsesEnglish = false
    original.createdAt = 100
    original.updatedAt = 200
    original.translationVersion = 3

    let row = original.csvCells().map(rawValue(of:))
    let restored = try XCTUnwrap(TKMTranslatedSubject(csvRow: row))

    XCTAssertEqual(restored, original)
  }

  // MARK: - Helpers

  /// Value of a cell as it would look after the CSV reader removed quoting.
  private func rawValue(of cell: TKMTranslatedSubject.CSVCell) -> String {
    switch cell {
    case let .quotedString(value): return value ?? ""
    case let .int64(value): return value.map(String.init) ?? ""
    case let .int32(value): return value.map(String.init) ?? ""
    case let .bool(value): return value.map(String.init) ?? ""
    }
  }

  /// Field names declared in `message TranslatedSubject` of translations.proto.
  /// Only handles plain `[optional|repeated] type name = number;` declarations.
  private func protoFieldNames() throws -> [String] {
    // translations.proto is not part of any Xcode target: it is read straight from the repo.
    // This file is <repo>/ios/Tests/<this file>, and the proto is <repo>/proto/translations.proto.
    let repoRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent() // Tests
      .deletingLastPathComponent() // ios
      .deletingLastPathComponent() // repo root
    let url = repoRoot.appendingPathComponent("proto/translations.proto")

    let source: String
    do {
      source = try String(contentsOf: url, encoding: .utf8)
    } catch {
      // A sandboxed test host (e.g. "My Mac (Designed for iPad)") may not be allowed to read
      // the repo folder. Run the tests on an iOS Simulator to execute this check.
      throw XCTSkip("Cannot read \(url.path): \(error.localizedDescription)")
    }

    // Drop line comments, which mention field names in prose.
    let withoutComments = source
      .components(separatedBy: .newlines)
      .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line }
      .joined(separator: "\n")

    // Keep only the body of the message (assumes it closes with "}" at the start of a line).
    let start = try XCTUnwrap(withoutComments.range(of: "message TranslatedSubject {"),
                              "message TranslatedSubject not found in translations.proto")
    let end = try XCTUnwrap(withoutComments.range(of: "\n}",
                                                  range: start.upperBound ..< withoutComments
                                                    .endIndex),
                            "Closing brace of message TranslatedSubject not found")
    let body = String(withoutComments[start.upperBound ..< end.lowerBound])

    let pattern =
      #"^\s*(?:optional\s+|repeated\s+)?[A-Za-z0-9_.]+\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*\d+"#
    let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    let nsBody = body as NSString
    return regex
      .matches(in: body, range: NSRange(location: 0, length: nsBody.length))
      .map { nsBody.substring(with: $0.range(at: 1)) }
  }
}
