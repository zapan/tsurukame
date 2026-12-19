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
import UIKit
import UniformTypeIdentifiers
import WaniKaniAPI

class DeveloperOptionsViewController: SettingsTableViewController, TKMViewController {
  private let services: TKMServices
  private var model: TableModel?

  init(services: TKMServices) {
    self.services = services
    if #available(iOS 13.0, *) {
      super.init(style: .insetGrouped)
    } else {
      super.init(style: .grouped)
    }
    navigationItem.title = "Developer options"
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // MARK: - TKMViewController

  var canSwipeToGoBack: Bool { true }

  // MARK: - UIViewController

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    navigationController?.isNavigationBarHidden = false
    rerender()
  }

  private func rerender() {
    let model = MutableTableModel(tableView: tableView)

    model.add(section: "WaniKani API")
    model.add(BasicModelItem(style: .subtitle,
                             title: "API base URL",
                             subtitle: Settings.apiBaseUrl,
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapApiBaseUrl()
      })

    model.add(section: "Diagnostics")
    model.add(BasicModelItem(style: .subtitle,
                             title: "Export local database",
                             subtitle: "To attach to bug reports or email to the developer",
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapExportDatabase()
      })

    model.add(BasicModelItem(style: .subtitle,
                             title: "Clear avatar image cache",
                             subtitle: "If your avatar isn't loading, try clearing the image cache.",
                             accessoryType: .none) { [unowned self] in didTapClearImageCache() })

    model.add(section: "Translations")
    model.add(BasicModelItem(style: .subtitle,
                             title: "Export translations table",
                             subtitle: "Export translations to a CSV file to make it easier to edit and refine the translations",
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapExportTranslationsToCSV()
      })

    model.add(BasicModelItem(style: .subtitle,
                             title: "Import translations table",
                             subtitle: "Update translations from a CSV file",
                             accessoryType: .disclosureIndicator) { [unowned self] in
        didTapImportTranslationsFromCSV()
      })

    self.model = model
    styleRows(model)
    model.reloadTable()
  }

  // MARK: - Presentation helpers

  private func presentAlert(title: String, message: String?) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
    present(alert, animated: true, completion: nil)
  }

  private func presentActivityController(activityItems: [Any]) {
    let activityController = UIActivityViewController(activityItems: activityItems,
                                                      applicationActivities: nil)
    // Required on iPad, where the activity controller is presented as a popover.
    if let popover = activityController.popoverPresentationController {
      popover.sourceView = view
      popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
      popover.permittedArrowDirections = []
    }
    present(activityController, animated: true, completion: nil)
  }

  // MARK: - Tap handlers

  private func didTapApiBaseUrl() {
    ApiBaseUrlAlert.present(from: self) { [unowned self] url in
      services.client.baseUrl = url
      rerender()
    }
  }

  private func didTapExportDatabase() {
    presentActivityController(activityItems: [LocalCachingClient.databaseUrl()])
  }

  private func didTapExportTranslationsToCSV() {
    do {
      let csv = try TranslationHelper(services: services).exportTranslationsToCSV()
      presentActivityController(activityItems: [csv])
    } catch let error as TranslationHelperError {
      presentAlert(title: error.title, message: error.description)
    } catch let error as CSVZipError {
      presentAlert(title: "Zip error", message: error.errorDescription)
    } catch {
      NSLog("didTapExportTranslationsToCsv unknow error!")
      presentAlert(title: "Export translations failed", message: error.localizedDescription)
    }
  }

  private func didTapImportTranslationsFromCSV() {
    let picker: UIDocumentPickerViewController
    if #available(iOS 14.0, *) {
      picker = UIDocumentPickerViewController(forOpeningContentTypes: [.commaSeparatedText, .zip])
    } else {
      picker =
        UIDocumentPickerViewController(documentTypes: ["public.comma-separated-values-text",
                                                       "public.zip-archive"],
                                       in: .import)
    }
    picker.delegate = self
    picker.allowsMultipleSelection = false
    present(picker, animated: true, completion: nil)
  }

  private func confirmImportTranslations(from url: URL) {
    let alert = UIAlertController(title: "Import translations?",
                                  message: "Translations in the local database will be updated " +
                                    "with the contents of \(url.lastPathComponent).",
                                  preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel, handler: nil))
    alert.addAction(UIAlertAction(title: "Import", style: .destructive) { [weak self] _ in
      self?.importTranslations(from: url)
    })
    present(alert, animated: true, completion: nil)
  }

  private func importTranslations(from url: URL) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }

      let result: (title: String, message: String)
      do {
        let importResult = try TranslationHelper(services: self.services)
          .importTranslationsFromCSV(sourceURL: url)
        result = ("Import translations finished", importResult.summary)
      } catch let error as TranslationHelperError {
        result = (error.title, error.description)
      } catch {
        result = ("Unknown error", error.localizedDescription)
      }

      DispatchQueue.main.async {
        self.presentAlert(title: result.title, message: result.message)
      }
    }
  }

  private func didTapClearImageCache() {
    HNKCache.shared().removeAllImages()
    presentAlert(title: "Image cache cleared", message: nil)
  }
}

// MARK: - UIDocumentPickerDelegate

extension DeveloperOptionsViewController: UIDocumentPickerDelegate {
  func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first else { return }
    confirmImportTranslations(from: url)
  }
}
