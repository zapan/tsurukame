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

/// Único sitio que decide qué proveedor se usa. Hoy: DeepL si hay API key configurada.
/// Cuando el usuario pueda elegir proveedor, solo cambia este método.
enum TranslationProviderFactory {
  static func makeCurrent() -> TranslationProvider? {
    let translationProvider = Settings.translationProvider
    let apiKey = TranslationProviderFactory.getApiKey(for: translationProvider)
    guard !apiKey.isEmpty else {
      return nil
    }

    switch translationProvider {
    case "DeepLProvider":
      return DeepLProvider(apiKey: apiKey)
    case "AzureProvider":
      return AzureProvider(subscriptionKey: apiKey, region: "westeurope")
    default:
      return nil
    }
  }

  static func getApiKey(for provider: String) -> String {
    switch provider {
    case "DeepLProvider":
      return Settings.deeplApiKey
    case "AzureProvider":
      return Settings.azureApiKey
    default:
      return ""
    }
  }

  static func setApiKey(for provider: String, apiKey: String) {
    switch provider {
    case "DeepLProvider":
      Settings.deeplApiKey = apiKey
    case "AzureProvider":
      Settings.azureApiKey = apiKey
    default:
      break
    }
  }
}
