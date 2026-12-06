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

final class DeepLProvider: TranslationProvider, UsageReportingProvider {
  private let apiKey: String
  private let useFreeAPI: Bool // true = api-free.deepl.com, false = api.deepl.com

  let name = "DeepL"
  let limits: TranslationLimits
  let rateLimit = RateLimitPolicy(minInterval: 0.2, maxInterval: 0.9, step: 0.1, maxRetries: 3)

  var configurationID: String {
    "deepl|\(useFreeAPI)|\(apiKey)"
  }

  init(apiKey: String, useFreeAPI: Bool = true) {
    self.apiKey = apiKey
    self.useFreeAPI = useFreeAPI

    // DeepL: máximo 50 textos y 128 kB por petición. El coste de cada texto es lo que ocupa en el
    // body form-urlencoded: "text=<urlEncoded>&".
    limits = TranslationLimits(maxTexts: 50,
                               maxPayload: 128 * 1024,
                               payloadCost: { DeepLProvider.formEncode($0).utf8.count + 6 })
  }

  private var baseURL: String {
    useFreeAPI ? "https://api-free.deepl.com/v2" : "https://api.deepl.com/v2"
  }

  // MARK: - TranslationProvider

  func supports(_: TranslationLanguage) -> Bool {
    true
  }

  func translate(_ request: TranslationRequest) -> Promise<TranslationResponse> {
    guard let url = URL(string: baseURL + "/translate") else {
      return Promise(error: TranslationError.invalidResponse)
    }

    var urlRequest = URLRequest(url: url)
    urlRequest.httpMethod = "POST"
    urlRequest.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
    urlRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

    var components = request.texts.map { "text=\(DeepLProvider.formEncode($0))" }
    components.append("target_lang=\(request.targetLanguage.rawValue)")
    if request.format == .html {
      components.append("tag_handling=html") // Preserve HTML-like tags
    }
    components.append("split_sentences=0") // Don't split sentences

    urlRequest.httpBody = components.joined(separator: "&").data(using: .utf8)
    let bodySize = urlRequest.httpBody?.count ?? 0
    NSLog("[TR:API] 🚀 DeepL Request: \(request.texts.count) texts, \(bodySize) bytes (\(String(format: "%.2f", Double(bodySize) / 1024.0)) kB)")

    let expectedCount = request.texts.count

    return Promise { seal in
      let task = URLSession.shared.dataTask(with: urlRequest) { data, response, error in
        if let error = error {
          NSLog("[TR:API] ❌ Network error: \(error.localizedDescription)")
          seal.reject(TranslationError.networkError(error))
          return
        }

        guard let httpResponse = response as? HTTPURLResponse else {
          NSLog("[TR:API] ❌ Invalid response type")
          seal.reject(TranslationError.invalidResponse)
          return
        }

        switch httpResponse.statusCode {
        case 200:
          break // Success, continue to parsing
        case 403:
          NSLog("[TR:API] ❌ API Key Invalid (403)")
          seal.reject(TranslationError.apiKeyInvalid)
          return
        case 429:
          let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
            .flatMap { TimeInterval($0) }
          NSLog("[TR:API] ⚠️  Rate limited (429)")
          seal.reject(TranslationError.rateLimited(retryAfter: retryAfter))
          return
        case 456:
          NSLog("[TR:API] ❌ Quota exceeded (456) - Fetching usage details...")
          self.fetchUsage().done { usage in
            NSLog("[TR:API] 📊 Usage: \(usage.characterCount)/\(usage.characterLimit) characters (\(String(format: "%.1f", usage.usagePercentage))%), remaining: \(usage.remainingCharacters)")
            seal.reject(TranslationError.quotaExceeded)
          }.catch { _ in
            seal.reject(TranslationError.quotaExceeded)
          }
          return
        default:
          NSLog("[TR:API] ❌ HTTP \(httpResponse.statusCode)")
          seal.reject(TranslationError.invalidResponse)
          return
        }

        guard let data = data else {
          NSLog("[TR:API] ❌ No data in response")
          seal.reject(TranslationError.invalidResponse)
          return
        }

        do {
          guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let translations = json["translations"] as? [[String: Any]] else {
            NSLog("[TR:API] ❌ Invalid JSON structure")
            seal.reject(TranslationError.invalidResponse)
            return
          }

          let texts = translations.compactMap { $0["text"] as? String }
          guard texts.count == expectedCount else {
            NSLog("[TR:API] ❌ Count mismatch: sent \(expectedCount), got \(texts.count)")
            seal.reject(TranslationError.invalidResponse)
            return
          }

          NSLog("[TR:API] ✅ HTTP 200 - Received \(texts.count) translations")
          seal.fulfill(TranslationResponse(texts: texts))
        } catch {
          NSLog("[TR:API] ❌ JSON parsing error: \(error.localizedDescription)")
          seal.reject(TranslationError.invalidResponse)
        }
      }

      task.resume()
    }
  }

  // MARK: - UsageReportingProvider

  func fetchUsage() -> Promise<TranslationUsage> {
    guard let url = URL(string: baseURL + "/usage") else {
      return Promise(error: TranslationError.invalidResponse)
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")

    NSLog("[TR:Usage] 📊 Fetching usage information from DeepL API")

    return Promise { seal in
      let task = URLSession.shared.dataTask(with: request) { data, response, error in
        if let error = error {
          NSLog("[TR:Usage] ❌ Network error: \(error.localizedDescription)")
          seal.reject(TranslationError.networkError(error))
          return
        }

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200,
              let data = data else {
          NSLog("[TR:Usage] ❌ Invalid response")
          seal.reject(TranslationError.invalidResponse)
          return
        }

        do {
          guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            NSLog("[TR:Usage] ❌ Invalid JSON structure")
            seal.reject(TranslationError.invalidResponse)
            return
          }

          let characterCount = json["character_count"] as? Int ?? 0
          let characterLimit = json["character_limit"] as? Int ?? 0
          let usage = TranslationUsage(characterCount: characterCount,
                                       characterLimit: characterLimit,
                                       usagePercentage: characterLimit > 0
                                         ? Double(characterCount) / Double(characterLimit) * 100
                                         : 0)

          NSLog("[TR:Usage] ✅ Usage: \(characterCount)/\(characterLimit) characters (\(String(format: "%.1f", usage.usagePercentage))%)")
          seal.fulfill(usage)
        } catch {
          NSLog("[TR:Usage] ❌ JSON parsing error: \(error.localizedDescription)")
          seal.reject(TranslationError.invalidResponse)
        }
      }

      task.resume()
    }
  }

  // MARK: - Encoding

  /// Solo caracteres ASCII sin significado en application/x-www-form-urlencoded.
  /// Antes se usaba `.urlQueryAllowed`, que deja sin codificar `&`, `=` y `+` y rompía el body si
  /// el texto los contenía.
  private static let formAllowed = CharacterSet(charactersIn:
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  static func formEncode(_ text: String) -> String {
    text.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? text
  }
}
