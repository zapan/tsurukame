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

/// Microsoft Azure Translator (Text Translation API v3.0).
///
/// No conforma a `UsageReportingProvider`: la API de traducción no expone el consumo (se consulta
/// en
/// Azure Monitor).
final class AzureProvider: TranslationProvider {
  struct Configuration {
    /// Clave del recurso Translator (Azure Portal > recurso > Keys and Endpoint).
    let subscriptionKey: String
    /// Región del recurso (p. ej. "westeurope"). Obligatoria para recursos regionales y
    /// multiservicio; nil para un recurso global de un solo servicio.
    let region: String?
    /// URL base. El valor por defecto es el endpoint global.
    let endpoint: URL
    /// Idioma de origen. Se fija a inglés (el contenido de WaniKani) para no depender de la
    /// autodetección, que falla con textos cortos. nil = autodetectar.
    let sourceLanguage: String?

    static let globalEndpoint = URL(string: "https://api.cognitive.microsofttranslator.com")!

    init(subscriptionKey: String, region: String? = nil,
         endpoint: URL = Configuration.globalEndpoint,
         sourceLanguage: String? = "en") {
      self.subscriptionKey = subscriptionKey
      self.region = region
      self.endpoint = endpoint
      self.sourceLanguage = sourceLanguage
    }
  }

  private let configuration: Configuration

  let name = "Azure Translator"

  // Azure: máximo 1.000 elementos y 50.000 caracteres por petición. Azure cuenta code points Unicode;
  // el marcado HTML cuenta como caracteres.
  let limits = TranslationLimits(maxTexts: 1000,
                                 maxPayload: 50000,
                                 payloadCost: { $0.unicodeScalars.count })

  // Los límites de Azure son por cuota horaria de caracteres, no por segundo, así que basta un
  // espaciado pequeño. Si aun así responde 429 se sube el intervalo y se reintenta.
  let rateLimit = RateLimitPolicy(minInterval: 0.1, maxInterval: 1.0, step: 0.2, maxRetries: 3)

  var configurationID: String {
    [
      "azure",
      configuration.endpoint.absoluteString,
      configuration.region ?? "",
      configuration.sourceLanguage ?? "",
      configuration.subscriptionKey,
    ].joined(separator: "|")
  }

  init(configuration: Configuration) {
    self.configuration = configuration
  }

  convenience init(subscriptionKey: String, region: String? = nil) {
    self.init(configuration: Configuration(subscriptionKey: subscriptionKey, region: region))
  }

  // MARK: - TranslationProvider

  /// Azure rechaza los idiomas que no soporta con un 400 (mapeado a `.languageNotSupported`).
  func supports(_: TranslationLanguage) -> Bool {
    true
  }

  func translate(_ request: TranslationRequest) -> Promise<TranslationResponse> {
    guard let urlRequest = makeURLRequest(for: request) else {
      return Promise(error: TranslationError.invalidResponse)
    }

    let expectedCount = request.texts.count
    let charCount = request.texts.reduce(0) { $0 + limits.payloadCost($1) }
    NSLog("[TR:API] 🚀 Azure Request: \(expectedCount) texts, \(charCount) chars")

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

        guard httpResponse.statusCode == 200 else {
          seal.reject(AzureProvider.mapError(response: httpResponse, data: data))
          return
        }

        guard let data = data else {
          NSLog("[TR:API] ❌ No data in response")
          seal.reject(TranslationError.invalidResponse)
          return
        }

        do {
          // [{"translations":[{"text":"...","to":"es"}]}, ...]
          guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            NSLog("[TR:API] ❌ Invalid JSON structure")
            seal.reject(TranslationError.invalidResponse)
            return
          }

          let texts = items.compactMap { item in
            (item["translations"] as? [[String: Any]])?.first?["text"] as? String
          }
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

  // MARK: - Request

  private func makeURLRequest(for request: TranslationRequest) -> URLRequest? {
    guard var components = URLComponents(url: configuration.endpoint
      .appendingPathComponent("translate"),
      resolvingAgainstBaseURL: false) else {
      return nil
    }

    var query = [
      URLQueryItem(name: "api-version", value: "3.0"),
      URLQueryItem(name: "to", value: AzureProvider.languageCode(for: request.targetLanguage)),
      URLQueryItem(name: "textType", value: request.format == .html ? "html" : "plain"),
    ]
    if let source = configuration.sourceLanguage {
      query.append(URLQueryItem(name: "from", value: source))
    }
    components.queryItems = query

    guard let url = components.url,
          let body = try? JSONSerialization.data(withJSONObject: request.texts.map { ["Text": $0] })
    else {
      return nil
    }

    var urlRequest = URLRequest(url: url)
    urlRequest.httpMethod = "POST"
    urlRequest.httpBody = body
    urlRequest.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
    urlRequest.setValue(configuration.subscriptionKey,
                        forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
    if let region = configuration.region, !region.isEmpty {
      urlRequest.setValue(region, forHTTPHeaderField: "Ocp-Apim-Subscription-Region")
    }
    // Permite a Microsoft localizar la petición si hay que abrir una incidencia.
    urlRequest.setValue(UUID().uuidString, forHTTPHeaderField: "X-ClientTraceId")
    return urlRequest
  }

  // MARK: - Errors

  /// Azure devuelve `{"error":{"code":403001,"message":"..."}}`: el código de 6 dígitos son los 3
  /// del
  /// HTTP status más 3 de detalle.
  private static func mapError(response: HTTPURLResponse, data: Data?) -> TranslationError {
    let code = errorCode(from: data)
    let requestId = response.value(forHTTPHeaderField: "X-RequestId") ?? "-"
    NSLog("[TR:API] ❌ HTTP \(response.statusCode), Azure code \(code.map(String.init) ?? "-"), X-RequestId \(requestId)")

    switch (response.statusCode, code) {
    case (401, _):
      return .apiKeyInvalid
    case (403, 403_001?):
      return .quotaExceeded // El plan gratuito agotó su cuota
    case (403, _):
      return .apiKeyInvalid
    case (429, _):
      let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
        .flatMap { TimeInterval($0) }
      return .rateLimited(retryAfter: retryAfter)
    case (400, 400_019?), (400, 400_023?), (400, 400_035?), (400, 400_036?):
      return .languageNotSupported
    default:
      // 400 de límites (400050, 400072, 400077), 408, 5xx...: no son fatales; el lote se reintenta
      // en el siguiente sync.
      return .invalidResponse
    }
  }

  private static func errorCode(from data: Data?) -> Int? {
    guard let data = data,
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let error = json["error"] as? [String: Any] else {
      return nil
    }
    return error["code"] as? Int
  }

  // MARK: - Languages

  /// `TranslationLanguage.rawValue` usa códigos estilo DeepL ("ES", "PT-BR"...). Azure usa
  /// minúsculas y alguna variante distinta.
  private static let languageOverrides: [String: String] = [
    "PT-BR": "pt", // En Azure "pt" es portugués de Brasil
    "PT-PT": "pt-pt",
    "EN-GB": "en",
    "EN-US": "en",
    "ES-419": "es",
    "ZH": "zh-Hans",
    "ZH-HANS": "zh-Hans",
    "ZH-HANT": "zh-Hant",
  ]

  static func languageCode(for language: TranslationLanguage) -> String {
    let raw = language.rawValue.uppercased()
    return languageOverrides[raw] ?? language.rawValue.lowercased()
  }
}
