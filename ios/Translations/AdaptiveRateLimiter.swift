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

/// Espaciado mínimo entre peticiones que sube cada vez que el proveedor responde "rate limited".
/// Debe haber UNA instancia por proveedor configurado (la crea `TranslationService`).
final class AdaptiveRateLimiter {
  private let policy: RateLimitPolicy
  private let queue = DispatchQueue(label: "com.app.translation.ratelimit")
  private var interval: TimeInterval
  private var lastRequestTime: Date = .distantPast

  init(policy: RateLimitPolicy) {
    self.policy = policy
    interval = policy.minInterval
    NSLog("[TR:RateLimit] 🟢 Initialized with minimum request interval: \(interval)s")
  }

  /// Se resuelve cuando se puede enviar la siguiente petición.
  func wait() -> Promise<Void> {
    Promise { seal in
      queue.async {
        let now = Date()
        let elapsed = now.timeIntervalSince(self.lastRequestTime)

        if elapsed < self.interval {
          let delay = self.interval - elapsed
          self.lastRequestTime = now.addingTimeInterval(delay)
          DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            seal.fulfill(())
          }
        } else {
          self.lastRequestTime = now
          seal.fulfill(())
        }
      }
    }
  }

  /// Sube el intervalo tras un rate limit y devuelve cuánto esperar antes de reintentar.
  func registerRateLimited(retryAfter: TimeInterval?) -> TimeInterval {
    queue.sync {
      let newInterval = min(interval + policy.step, policy.maxInterval)
      NSLog("[TR:RateLimit] ⚠️  Rate limited! Increasing interval from \(String(format: "%.1f", interval))s to \(String(format: "%.1f", newInterval))s")
      interval = newInterval
      return max(newInterval, retryAfter ?? 0)
    }
  }

  var maxRetries: Int {
    policy.maxRetries
  }
}
