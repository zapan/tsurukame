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

/// Sustituye los tags de WaniKani (`<radical>`, `<kanji>`, `<vocabulary>`, `<reading>`) por
/// placeholders antes de traducir y los restaura después. No depende del proveedor.
enum MarkupPreserver {
  typealias TagMap = [String: (tag: String, content: String)]

  static func extract(from text: String) -> (plainText: String, tagMap: TagMap) {
    var result = text
    var tagMap: TagMap = [:]
    var tagCounter = 0

    // Regex to find tags: <TAG>content</TAG>
    let pattern = "<(radical|kanji|vocabulary|reading)>([^<]+)</\\1>"
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
      return (text, [:])
    }

    let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))

    // Process in reverse order to not affect indices
    for match in matches.reversed() {
      guard let tagRange = Range(match.range(at: 1), in: text),
            let contentRange = Range(match.range(at: 2), in: text),
            let fullRange = Range(match.range, in: text) else { continue }

      let tag = String(text[tagRange])
      let content = String(text[contentRange])
      let placeholder = "{{TAG_\(tagCounter)_START}}\(content){{TAG_\(tagCounter)_END}}"

      tagMap["TAG_\(tagCounter)"] = (tag: tag, content: content)
      result.replaceSubrange(fullRange, with: placeholder)
      tagCounter += 1
    }

    return (result, tagMap)
  }

  static func restore(in text: String, using tagMap: TagMap) -> String {
    var result = text

    // Sort by numeric index to process in a consistent order
    let sortedKeys = tagMap.keys.sorted { key1, key2 in
      index(of: key1) < index(of: key2)
    }

    for key in sortedKeys {
      guard let value = tagMap[key] else { continue }

      let startPlaceholder = "{{\(key)_START}}"
      let endPlaceholder = "{{\(key)_END}}"

      // Find the translated content between placeholders
      guard let startRange = result.range(of: startPlaceholder),
            let endRange = result.range(of: endPlaceholder) else {
        NSLog("[TR] Warning: Placeholders not found for key: \(key)")
        continue
      }

      guard startRange.upperBound <= endRange.lowerBound else {
        NSLog("[TR] Error: Invalid range order for key: \(key). Start: \(startRange.upperBound), End: \(endRange.lowerBound)")
        continue
      }

      let translatedContent = String(result[startRange.upperBound ..< endRange.lowerBound])
      let fullRange = startRange.lowerBound ..< endRange.upperBound

      // Replace with the original tag
      result.replaceSubrange(fullRange, with: "<\(value.tag)>\(translatedContent)</\(value.tag)>")
    }

    return result
  }

  private static func index(of key: String) -> Int {
    Int(key.replacingOccurrences(of: "TAG_", with: "")) ?? 0
  }
}
