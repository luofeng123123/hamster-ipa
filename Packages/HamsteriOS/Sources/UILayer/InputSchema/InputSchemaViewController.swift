//
//  InputSchemaViewController.swift
//  Hamster
//
//  Created by morse on 2023/6/12.
//

import Combine
import HamsterUIKit
import UIKit
import UniformTypeIdentifiers

/// 输入方案设置
class InputSchemaViewController: NibLessViewController {
  private let inputSchemaViewModel: InputSchemaViewModel
  private let documentPickerViewController: UIDocumentPickerViewController
  /// 「导入词库」文件选择器：支持 .dict.yaml / .txt / .zip
  private lazy var userDictDocumentPicker: UIDocumentPickerViewController = {
    let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    vc.delegate = self
    vc.allowsMultipleSelection = false
    if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: nil)?.appendingPathComponent("Documents") {
      vc.directoryURL = iCloudURL
    } else {
      vc.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    return vc
  }()
  private lazy var cloudInputSchemaViewController: CloudInputSchemaViewController = .init(inputSchemaViewModel: inputSchemaViewModel)
  private lazy var remoteInputSchemaViewController: RemoteResourceListViewController = .init(
    kind: .inputSchema,
    inputSchemaViewModel: inputSchemaViewModel
  )
  private lazy var remoteGrammarModelViewController: RemoteResourceListViewController = .init(
    kind: .grammarModel,
    inputSchemaViewModel: inputSchemaViewModel
  )

  private var subscriptions = Set<AnyCancellable>()

  init(inputSchemaViewModel: InputSchemaViewModel, documentPickerViewController: UIDocumentPickerViewController) {
    self.inputSchemaViewModel = inputSchemaViewModel
    self.documentPickerViewController = documentPickerViewController

    super.init()

    self.documentPickerViewController.delegate = self

    // 导航栏导入按钮
    let importItem = UIBarButtonItem(systemItem: .add)
    importItem.menu = inputSchemaViewModel.inputSchemaMenus()
    navigationItem.rightBarButtonItem = importItem

    inputSchemaViewModel.presentDocumentPickerPublisher
      .receive(on: DispatchQueue.main)
      .sink { [weak self] in
        guard let self else { return }
        switch $0 {
        case .documentPicker: self.presentDocumentPicker()
        case .importUserDict: self.present(self.userDictDocumentPicker, animated: true, completion: nil)
        case .remoteInputSchema: self.presentRemoteInputSchema()
        case .remoteGrammarModel: self.presentRemoteGrammarModel()
        case .downloadCloudInputSchema: self.presentCloudInputSchema()
        default: return
        }
      }
      .store(in: &subscriptions)

    // 异常订阅
    inputSchemaViewModel.errorMessagePublisher
      .receive(on: DispatchQueue.main)
      .sink { [unowned self] in
        presentError(error: $0)
      }
      .store(in: &subscriptions)
  }

  /// Present the document picker.
  func presentDocumentPicker() {
    present(documentPickerViewController, animated: true, completion: nil)
  }

  /// 远程方案下载（万象 Pure / GPL 雾凇拼音 / 自定义链接）
  func presentRemoteInputSchema() {
    navigationController?.pushViewController(remoteInputSchemaViewController, animated: true)
  }

  /// 远程语法模型下载（万象语法模型 / 自定义链接）
  func presentRemoteGrammarModel() {
    navigationController?.pushViewController(remoteGrammarModelViewController, animated: true)
  }

  /// 云存储输入方案下载
  func presentCloudInputSchema() {
    navigationController?.pushViewController(cloudInputSchemaViewController, animated: true)
  }
}

// MARK: override UIViewController

extension InputSchemaViewController {
  override func loadView() {
    title = "输入方案设置"
    view = InputSchemaRootView(inputSchemaViewModel: inputSchemaViewModel)
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)

    inputSchemaViewModel.reloadTableStateSubject.send(true)
  }
}

extension InputSchemaViewController: UIDocumentPickerDelegate {
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard !urls.isEmpty else {
      return
    }
    Task {
      if controller === userDictDocumentPicker {
        await self.inputSchemaViewModel.importUserDict(fileURL: urls[0])
      } else {
        await self.inputSchemaViewModel.importZipFile(fileURL: urls[0])
      }
    }
  }
}
