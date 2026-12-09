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

// MARK: - Errors

enum TranslationError: Error, LocalizedError {
  case apiKeyInvalid
  case quotaExceeded
  case rateLimited(retryAfter: TimeInterval?)
  case networkError(Error)
  case invalidResponse
  case languageNotSupported
  case emptyText
  case tagPreservationFailed

  /// Errores tras los que seguir enviando peticiones no tiene sentido (todas fallarían igual).
  /// Las colas de traducción se detienen al encontrarlos.
  var isFatal: Bool {
    switch self {
    case .apiKeyInvalid, .quotaExceeded, .rateLimited, .languageNotSupported:
      return true
    case .networkError, .invalidResponse, .emptyText, .tagPreservationFailed:
      return false
    }
  }

  var errorDescription: String? {
    switch self {
    case .apiKeyInvalid:
      return "The translation API key is missing or invalid. Please check your configuration."
    case .quotaExceeded:
      return "The translation quota has been exceeded. Please wait until it renews or upgrade your plan."
    case .rateLimited:
      return "The translation service is limiting requests. Please try again later."
    case let .networkError(error):
      return "Network error: \(error.localizedDescription)"
    case .invalidResponse:
      return "Invalid response from the translation service."
    case .languageNotSupported:
      return "Target language is not supported by the translation service."
    case .emptyText:
      return "Cannot translate empty text."
    case .tagPreservationFailed:
      return "Failed to preserve HTML tags in translation."
    }
  }
}

// MARK: - Neutral request / response types

enum TextFormat {
  /// Texto plano.
  case plain
  /// Texto con marcado tipo HTML (p. ej. `<radical>`, `<kanji>`) que el proveedor debe respetar.
  case html
}

struct TranslationRequest {
  /// Textos no vacíos. El orden de la respuesta coincide con este.
  let texts: [String]
  let targetLanguage: TranslationLanguage
  let format: TextFormat
}

struct TranslationResponse {
  /// Misma cantidad y orden que `TranslationRequest.texts`.
  let texts: [String]
}

/// Límites de una única petición. Cada proveedor mide el "tamaño" a su manera (bytes,
/// caracteres...),
/// por eso expone `payloadCost`.
struct TranslationLimits {
  let maxTexts: Int
  let maxPayload: Int
  let payloadCost: (String) -> Int
}

struct RateLimitPolicy {
  let minInterval: TimeInterval
  let maxInterval: TimeInterval
  let step: TimeInterval
  let maxRetries: Int
}

struct TranslationUsage {
  let characterCount: Int
  let characterLimit: Int
  let usagePercentage: Double

  var remainingCharacters: Int {
    characterLimit - characterCount
  }
}

@available(*, deprecated, renamed: "TranslationUsage")
typealias DeepLUsage = TranslationUsage

// MARK: - Provider protocol

protocol TranslationProvider {
  /// Nombre para logs.
  var name: String { get }

  /// Cambia si cambia cualquier parámetro que afecte a las peticiones (clave, endpoint...).
  /// Quien cachee un `TranslationService` lo reconstruye cuando este valor cambia.
  var configurationID: String { get }

  var limits: TranslationLimits { get }
  var rateLimit: RateLimitPolicy { get }

  func supports(_ language: TranslationLanguage) -> Bool

  /// Una única petición, sin rate limiting ni reintentos (eso lo hace `TranslationService`).
  /// Debe mapear los fallos del proveedor a `TranslationError`.
  func translate(_ request: TranslationRequest) -> Promise<TranslationResponse>
}

/// Capacidad opcional: no todos los proveedores exponen el consumo.
protocol UsageReportingProvider: TranslationProvider {
  func fetchUsage() -> Promise<TranslationUsage>
}
