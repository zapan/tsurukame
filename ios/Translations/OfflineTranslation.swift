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

extension Notification.Name {
  /// La capa de lectura la publica (userInfo["subjectId"]: Int64) cuando una traducción guardada ya
  /// no coincide con el contenido del subject. `OfflineTranslation` la retraduce en segundo plano.
  static let translationOutdated = Notification.Name("TKMTranslationOutdated")
}

/// Traduce subjects en segundo plano, de uno en uno en cuanto a unidad de trabajo (cada subject es
/// un
/// `TKMTranslatedSubject` completo que se guarda de forma atómica) y en lotes en cuanto a
/// peticiones.
///
/// Como `OfflineAudio`, una cola serial (`queue`) es dueña de todo el estado. A diferencia de
/// `OfflineAudio`, aquí la serialización es real: hay como mucho UNA petición en vuelo, porque el
/// rate limit y la cuota del proveedor lo exigen. Los lotes se forman al ejecutar, cogiendo de la
/// cola los subjects más prioritarios que quepan en `provider.limits`.
final class OfflineTranslation {
  enum Priority: Int {
    case background = 0
    /// Alguien está mirando ese subject: se cuela delante de lo programado.
    case visible = 1
  }

  struct Summary {
    let requested: Int
    let translated: Int
    let failed: Int
  }

  private enum JobOutcome {
    case success(TKMTranslatedSubject)
    case failure(Error)
  }

  private enum JobState {
    case queued
    case running
  }

  private struct JobKey: Hashable {
    let subjectId: Int64
    let lang: String
  }

  private final class Job {
    let key: JobKey
    let subject: TKMSubject
    let lang: TranslationLanguage
    let order: Int
    var priority: Priority
    var state: JobState = .queued
    var completions: [(JobOutcome) -> Void] = []

    init(key: JobKey, subject: TKMSubject, lang: TranslationLanguage, priority: Priority,
         order: Int) {
      self.key = key
      self.subject = subject
      self.lang = lang
      self.priority = priority
      self.order = order
    }
  }

  private var services: TKMServices!

  // Serial queue. Owns ALL the mutable state below.
  private let queue = DispatchQueue(label: "offlinetranslation", qos: .utility)
  private var service: TranslationService?
  private var jobs: [JobKey: Job] = [:]
  private var nextOrder = 0
  private var inFlight = false
  // Set after a fatal error (quota, key...). Cleared by the next explicit request.
  private var paused = false
  // Subjects whose last attempt failed; automatic (outdated-triggered) retries wait a bit.
  private var cooldown: [Int64: Date] = [:]
  private static let cooldownInterval: TimeInterval = 60

  private let errorLock = NSLock()
  private var _lastError: TranslationError?
  private var autoSyncRunning = false // solo en `queue`
  private var outdatedScanNeeded = true // true al arrancar: un escaneo por lanzamiento
  private var observers: [NSObjectProtocol] = []

  /// Último error fatal (clave inválida, cuota agotada, rate limit). nil si todo va bien.
  var lastError: TranslationError? {
    errorLock.lock()
    defer { errorLock.unlock() }
    return _lastError
  }

  init(services: TKMServices) {
    self.services = services

    // Mismo patrón que OfflineAudio: .lccUserInfoChanged se publica al final de cada sync.
    observers.append(NotificationCenter.default
      .addObserver(forName: .lccUserInfoChanged, object: nil, queue: nil) { [weak self] _ in
        self?.autoSync()
      })

    // Hoy nadie observa esta: se publica cuando WaniKani trae subjects nuevos o cambiados.
    observers.append(NotificationCenter.default
      .addObserver(forName: .lccSubjectsChanged, object: nil, queue: nil) { [weak self] _ in
        self?.queue.async {
          self?.outdatedScanNeeded = true
        }
      })

    observers.append(NotificationCenter.default
      .addObserver(forName: .translationOutdated, object: nil, queue: nil) { [weak self] note in
        self?.subjectOutdated(note)
      })
  }

  deinit {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
  }

  private func autoSync() {
    queue.async {
      guard Settings.translationsEnabled, Settings.translationAutoDownload,
            !self.autoSyncRunning else { return }
      self.autoSyncRunning = true
      self.sync(progress: Progress(totalUnitCount: -1))
        .ensure(on: self.queue) { self.autoSyncRunning = false }
    }
  }

  // MARK: - Public API

  /// Sincronización automática: retraduce hasta 50 subjects desactualizados y traduce hasta 20
  /// nuevos
  /// (hasta el nivel del usuario + 1). Nunca falla: los errores quedan en `lastError`.
  /// Se resuelve cuando todos los subjects pedidos han terminado (traducidos o fallidos).
  func sync(progress: Progress) -> Promise<Void> {
    Promise<Summary> { seal in
      queue.async {
        func skip() {
          progress.totalUnitCount = 1
          progress.completedUnitCount = 1
          seal.fulfill(Summary(requested: 0, translated: 0, failed: 0))
        }

        guard Settings.translationsEnabled,
              self.currentService() != nil,
              self.services.localCachingClient.reachability.isReachable() else {
          skip()
          return
        }

        if !Settings.translationCellular,
           !self.services.localCachingClient.reachability.isReachableViaWiFi() {
          NSLog("[TR] Skipping translation sync: cellular disabled and not on WiFi")
          skip()
          return
        }

        self.resume()

        let lang = Settings.translationLanguage

        // Outdated first (they replace an existing translation only when the new one is ready)
        let outdated = self.services.localCachingClient.getOutdatedTranslations(targetLang: lang,
                                                                                limit: 50)
          .compactMap { self.services.localCachingClient.getSubject(id: $0) }

        // Then new subjects, only up to the user's current level + 1 (for upcoming lessons)
        let userLevel = self.services.localCachingClient.getUserInfo()?.level ?? 1
        let maxLevel = min(userLevel + 1, 60)
        let fresh = self.services.localCachingClient.getUntranslatedSubjects(targetLang: lang,
                                                                             limit: 20, // 20
                                                                             // subjects per sync
                                                                             maxLevel: maxLevel)

        NSLog("[TR] Sync: \(outdated.count) outdated + \(fresh.count) new subjects (up to level \(maxLevel))")

        self.enqueue(subjects: outdated + fresh, lang: lang, priority: .background,
                     progress: progress, rejectOnFatal: false)
          .done { seal.fulfill($0) }
          .catch { seal.reject($0) }
      }
    }
    .asVoid()
    .recover { error -> Promise<Void> in
      NSLog("[TR] Sync finished with error: \(error)")
      return .value(())
    }
  }

  /// Descarga manual: traduce los subjects sin traducción hasta `upToLevel`.
  /// Se rechaza si no hay proveedor configurado o si ocurre un error fatal (cuota, clave...).
  func download(upToLevel: Int32, progress: Progress) -> Promise<Void> {
    Promise<Summary> { seal in
      queue.async {
        guard Settings.translationsEnabled, self.currentService() != nil else {
          seal.reject(TranslationError.apiKeyInvalid)
          return
        }

        self.resume()

        let lang = Settings.translationLanguage
        let untranslated = self.services.localCachingClient
          .getUntranslatedSubjects(targetLang: lang,
                                   limit: 1000,
                                   // Get many for manual download
                                   maxLevel: upToLevel)
        NSLog("[TR] Manually downloading translations for \(untranslated.count) subjects")

        self.enqueue(subjects: untranslated, lang: lang, priority: .background,
                     progress: progress, rejectOnFatal: true)
          .done { seal.fulfill($0) }
          .catch { seal.reject($0) }
      }
    }
    .asVoid()
  }

  /// Traduce un subject ya, por delante de lo programado. Si ya estaba en cola, lo promociona y
  /// comparte el resultado.
  func translateNow(subject: TKMSubject) -> Promise<TKMTranslatedSubject> {
    Promise { seal in
      queue.async {
        guard Settings.translationsEnabled, self.currentService() != nil else {
          seal.reject(TranslationError.apiKeyInvalid)
          return
        }

        self.resume()
        self.addJob(subject, lang: Settings.translationLanguage, priority: .visible) { outcome in
          switch outcome {
          case let .success(translated): seal.fulfill(translated)
          case let .failure(error): seal.reject(error)
          }
        }
        self.pump()
      }
    }
  }

  /// Descarta todo lo que aún no se ha enviado. La petición en vuelo termina y se guarda: sus
  /// caracteres ya se han facturado.
  func cancelPending() {
    queue.async {
      self.cancelQueued(where: { _ in true }, error: PMKError.cancelled)
    }
  }

  // MARK: - Enqueueing (always on `queue`)

  @discardableResult
  private func enqueue(subjects: [TKMSubject], lang: TranslationLanguage, priority: Priority,
                       progress: Progress?, rejectOnFatal: Bool) -> Promise<Summary> {
    // Lo pendiente en otro idioma ya no interesa.
    cancelQueued(where: { $0.lang != lang }, error: PMKError.cancelled)

    var seen = Set<Int64>()
    let unique = subjects.filter { seen.insert($0.id).inserted }

    let (promise, seal) = Promise<Summary>.pending()
    let total = unique.count
    var remaining = total
    var translated = 0
    var failed = 0
    var fatal: Error?

    progress?.totalUnitCount = Int64(total)

    guard total > 0 else {
      progress?.completedUnitCount = 0
      seal.fulfill(Summary(requested: 0, translated: 0, failed: 0))
      return promise
    }

    for subject in unique {
      addJob(subject, lang: lang, priority: priority) { outcome in
        switch outcome {
        case .success:
          translated += 1
        case let .failure(error):
          failed += 1
          if rejectOnFatal, fatal == nil, (error as? TranslationError)?.isFatal == true {
            fatal = error
          }
        }

        // El progreso mide subjects procesados; los fallidos se reportan en Summary / lastError.
        progress?.completedUnitCount += 1
        remaining -= 1

        if remaining == 0 {
          if let fatal = fatal {
            seal.reject(fatal)
          } else {
            seal.fulfill(Summary(requested: total, translated: translated, failed: failed))
          }
        }
      }
    }

    pump()
    return promise
  }

  private func addJob(_ subject: TKMSubject, lang: TranslationLanguage, priority: Priority,
                      completion: @escaping (JobOutcome) -> Void) {
    let key = JobKey(subjectId: subject.id, lang: lang.rawValue)

    // Ya está en cola o en vuelo: compartir el resultado y, si procede, subir la prioridad.
    if let existing = jobs[key] {
      existing.completions.append(completion)
      if existing.state == .queued, priority.rawValue > existing.priority.rawValue {
        existing.priority = priority
      }
      return
    }

    let job = Job(key: key, subject: subject, lang: lang, priority: priority, order: nextOrder)
    nextOrder += 1
    job.completions = [completion]
    jobs[key] = job
  }

  // MARK: - Pump (always on `queue`)

  /// Si no hay nada en vuelo, coge el siguiente lote y lo envía. Al terminar vuelve a llamarse.
  private func pump() {
    guard !inFlight, !paused else { return }
    guard jobs.values.contains(where: { $0.state == .queued }) else { return }

    guard let service = currentService() else {
      NSLog("[TR:Queue] ❌ No translation provider configured")
      fail(with: TranslationError.apiKeyInvalid)
      return
    }

    let batch = takeBatch(limits: service.provider.limits)
    guard let lang = batch.first?.lang else { return }

    inFlight = true
    NSLog("[TR:Queue] 📦 Sending batch of \(batch.count) subject(s), \(jobs.count - batch.count) more waiting")

    service.translateSubjects(batch.map { $0.subject }, targetLang: lang)
      .done(on: queue) { [weak self] translated in
        self?.didTranslate(batch, translated)
      }
      .catch(on: queue) { [weak self] error in
        self?.didFail(batch, error)
      }
      .finally(on: queue) { [weak self] in
        self?.inFlight = false
        self?.pump()
      }
  }

  /// Subjects completos, por prioridad y luego en orden de llegada, mientras quepan en los límites.
  private func takeBatch(limits: TranslationLimits) -> [Job] {
    let queued = jobs.values
      .filter { $0.state == .queued }
      .sorted { lhs, rhs in
        if lhs.priority != rhs.priority {
          return lhs.priority.rawValue > rhs.priority.rawValue
        }
        return lhs.order < rhs.order
      }

    guard let first = queued.first else { return [] }

    var batch: [Job] = []
    var texts = 0
    var payload = 0

    for job in queued where job.lang == first.lang {
      let cost = limits.cost(of: job.subject)
      if !batch.isEmpty, texts + cost.texts > limits.maxTexts || payload + cost
        .payload > limits.maxPayload {
        break
      }
      batch.append(job)
      texts += cost.texts
      payload += cost.payload
    }

    batch.forEach { $0.state = .running }
    return batch
  }

  private func didTranslate(_ batch: [Job], _ translated: [TKMTranslatedSubject]) {
    let byId = Dictionary(translated.map { ($0.subjectID, $0) },
                          uniquingKeysWith: { first, _ in first })

    for job in batch {
      if let translation = byId[job.subject.id] {
        services.localCachingClient
          .saveTranslation(translation: translation) // REPLACE: sustituye la anterior si existía
        cooldown[job.subject.id] = nil
        finish(job, .success(translation))
      } else {
        finish(job, .failure(TranslationError.invalidResponse))
      }
    }
  }

  private func didFail(_ batch: [Job], _ error: Error) {
    let translationError = (error as? TranslationError) ?? TranslationError.networkError(error)
    NSLog("[TR:Queue] ❌ Batch failed: \(translationError)")

    if translationError.isFatal {
      // Todo lo que siga fallaría igual: parar la cola hasta la siguiente petición explícita.
      setLastError(translationError)
      paused = true
      batch.forEach { finish($0, .failure(translationError)) }
      cancelQueued(where: { _ in true }, error: translationError)
    } else {
      // Los subjects siguen sin traducir: el próximo sync los recoge.
      let until = Date().addingTimeInterval(OfflineTranslation.cooldownInterval)
      for job in batch {
        cooldown[job.subject.id] = until
        finish(job, .failure(translationError))
      }
    }
  }

  private func finish(_ job: Job, _ outcome: JobOutcome) {
    jobs[job.key] = nil
    job.completions.forEach { $0(outcome) }
  }

  private func cancelQueued(where predicate: (Job) -> Bool, error: Error) {
    let victims = jobs.values.filter { $0.state == .queued && predicate($0) }
    victims.forEach { finish($0, .failure(error)) }
  }

  private func fail(with error: TranslationError) {
    setLastError(error)
    paused = true
    cancelQueued(where: { _ in true }, error: error)
  }

  // MARK: - Outdated translations (on-demand)

  private func subjectOutdated(_ note: Notification) {
    guard let subjectId = note.userInfo?["subjectId"] as? Int64 else { return }

    queue.async {
      guard !self.paused, Settings.translationsEnabled else { return }
      if let until = self.cooldown[subjectId], until > Date() { return }
      guard self.currentService() != nil,
            let subject = self.services.localCachingClient.getSubject(id: subjectId) else { return }

      self.enqueue(subjects: [subject], lang: Settings.translationLanguage, priority: .visible,
                   progress: nil, rejectOnFatal: false)
    }
  }

  // MARK: - Helpers

  /// Una sola instancia de servicio (y por tanto un solo rate limiter) mientras no cambie la
  /// configuración del proveedor.
  private func currentService() -> TranslationService? {
    guard let provider = TranslationProviderFactory.makeCurrent() else {
      return nil
    }
    if let service = service, service.provider.configurationID == provider.configurationID {
      return service
    }
    let newService = TranslationService(provider: provider)
    service = newService
    return newService
  }

  /// Una petición explícita reactiva la cola tras un error fatal.
  private func resume() {
    paused = false
    setLastError(nil)
  }

  private func setLastError(_ error: TranslationError?) {
    errorLock.lock()
    _lastError = error
    errorLock.unlock()
  }
}
