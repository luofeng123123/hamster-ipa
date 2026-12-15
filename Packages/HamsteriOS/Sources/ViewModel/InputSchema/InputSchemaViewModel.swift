//
//  InputSchemaViewModel.swift
//  Hamster
//
//  Created by morse on 2023/6/13.
//
import CloudKit
import Combine
import HamsterKeyboardKit
import HamsterKit
import HamsterUIKit
import OSLog
import ProgressHUD
import RimeKit
import UIKit

public class InputSchemaViewModel {
  // MARK: properties

  public enum PresentType {
    case documentPicker
    case importUserDict
    case remoteInputSchema
    case remoteGrammarModel
    case downloadCloudInputSchema
    case uploadCloudInputSchema
    case inputSchema
  }

  public enum InstallType {
    case replace
    case overwrite
  }

  public struct InputSchemaInfo: Hashable {
    public var id: CKRecord.ID
    public var title: String
    public var author: String
    public var description: String
  }

  public let rimeContext: RimeContext
  public var inputSchemas = [InputSchemaInfo]()
  public var searchText = ""

  private let remoteDownloadStateSubject = CurrentValueSubject<RemoteDownloadState, Never>(.idle)
  public var remoteDownloadStatePublisher: AnyPublisher<RemoteDownloadState, Never> {
    remoteDownloadStateSubject.eraseToAnyPublisher()
  }
  public var currentRemoteDownloadState: RemoteDownloadState {
    remoteDownloadStateSubject.value
  }

  @MainActor
  private var activeRemoteDownloadService: RemoteResourceDownloadService?

  @MainActor
  private var isRemoteOperationInProgress = false

  /// 查询游标，用于分页加载 CloudKit 中的输入方案信息
  public var inputSchemaQueryCursor: CKQueryOperation.Cursor?

  /// 安装 Subject: 用于 conform 提示
  public let installInputSchemaSubject = PassthroughSubject<(InstallType, InputSchemaInfo), Never>()

  /// 搜索 Subject: 对查询字符做防抖处理，防止短时间多次查询
  public let inputSchemaSearchTextSubject = PassthroughSubject<String, Never>()

  /// 显示上传方案文件 zip documentPicker 控件
  public let presentUploadInputSchemaZipFileSubject = PassthroughSubject<Bool, Never>()

  /// zip UIDocumentPickerViewController 选择文件后回调
  public let uploadInputSchemaPickerFileSubject = PassthroughSubject<URL, Never>()

  /// 上传确认对话框
  public let uploadInputSchemaConfirmSubject = PassthroughSubject<() -> Void, Never>()

  public let inputSchemaDetailsSubject = PassthroughSubject<InputSchemaInfo, Never>()
  public var inputSchemaDetailsPublished: AnyPublisher<InputSchemaInfo, Never> {
    inputSchemaDetailsSubject.eraseToAnyPublisher()
  }

  private let inputSchemasReloadSubject = PassthroughSubject<Result<Bool, Error>, Never>()
  public var inputSchemasReloadPublished: AnyPublisher<Result<Bool, Error>, Never> {
    inputSchemasReloadSubject.eraseToAnyPublisher()
  }

  public let reloadTableStateSubject = PassthroughSubject<Bool, Never>()
  public var reloadTableStatePublisher: AnyPublisher<Bool, Never> {
    reloadTableStateSubject.eraseToAnyPublisher()
  }

  /// 注意: 这是私有属性，在 View 中订阅上面的 presentDocumentPickerPublisher 响应是否打开文档View
  /// 而在 ViewModel 内部使用 presentDocumentPickerSubject 发布状态
  private let presentDocumentPickerSubject = PassthroughSubject<PresentType, Never>()
  public var presentDocumentPickerPublisher: AnyPublisher<PresentType, Never> {
    presentDocumentPickerSubject.eraseToAnyPublisher()
  }

  public var errorMessagePublisher: AnyPublisher<ErrorMessage, Never> {
    errorMessageSubject.eraseToAnyPublisher()
  }

  private let errorMessageSubject = PassthroughSubject<ErrorMessage, Never>()

  // MARK: methods

  public init(rimeContext: RimeContext) {
    self.rimeContext = rimeContext
  }
}

// MARK: - CloudKit 方案管理

extension InputSchemaViewModel {
  private func callbackHandler(_ result: Result<(matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?), Error>, appendState: Bool) {
    if case .failure(let failure) = result {
      Logger.statistics.error("\(failure.localizedDescription)")
      inputSchemasReloadSubject.send(Result.failure(failure))
      return
    }

    if case .success(let success) = result {
      var inputSchemas = appendState ? self.inputSchemas : [InputSchemaInfo]()
      success.matchResults.forEach { id, result in
        if case .success(let record) = result {
          guard let title = record.value(forKey: "title") as? String else { return }
          guard let author = record.value(forKey: "author") as? String else { return }
          guard let descriptions = record.value(forKey: "descriptions") as? String else { return }
          let info = InputSchemaInfo(id: id, title: title, author: author, description: descriptions)
          inputSchemas.append(info)
        }
      }
      self.inputSchemas = inputSchemas
      self.inputSchemaQueryCursor = success.queryCursor
      inputSchemasReloadSubject.send(Result.success(true))
    }
  }

  /// 初始加载 CloudKit 开源输入方案列表
  func initialLoadCloudInputSchema(_ title: String = "") {
    Task {
      do {
        await ProgressHUD.animate("加载中……", AnimationType.circleRotateChase, interaction: false)
        try await CloudKitHelper.shared.inputSchemaList(title) { [unowned self] result in
          self.callbackHandler(result, appendState: false)
        }
      } catch {
        inputSchemasReloadSubject.send(Result.failure(error))
      }
    }
  }

  /// 根据游标加载 CloudKit 开源输入方案列表
  func loadCloudInputSchemaByCursor() {
    guard let cursor = self.inputSchemaQueryCursor else { return }
    Task {
      await ProgressHUD.animate("加载中……", AnimationType.circleRotateChase, interaction: false)
      try await CloudKitHelper.shared.inputSchemaListByCursor(cursor) { [unowned self] result in
        self.callbackHandler(result, appendState: true)
      }
    }
  }

  /// 覆盖安装下载的方案，相同文件名文件覆盖，不同文件名追加
  func installInputSchemaByOverwrite(_ info: InputSchemaInfo) async {
    let fm = FileManager.default
    let tempInputSchemaZipFile = fm.temporaryDirectory.appendingPathComponent("rime.zip")
    do {
      try await downloadInputSchema(info.id, dst: tempInputSchemaZipFile)
      // 安装
      await importZipFile(fileURL: tempInputSchemaZipFile)
      presentDocumentPickerSubject.send(.inputSchema)
    } catch {
      Logger.statistics.error("\(error.localizedDescription)")
      await ProgressHUD.failed(error, interaction: false, delay: 3)
    }
  }

  /// 替换安装下载的方案，删除 Rime 目录，并用下载方案替换 Rime 目录
  func installInputSchemaByReplace(_ info: InputSchemaInfo) async {
    let fm = FileManager.default
    let tempInputSchemaZipFile = fm.temporaryDirectory.appendingPathComponent("rime.zip")
    do {
      try await downloadInputSchema(info.id, dst: tempInputSchemaZipFile)
      // 安装
      await importZipFile(fileURL: tempInputSchemaZipFile, replace: true)
      presentDocumentPickerSubject.send(.inputSchema)
    } catch {
      Logger.statistics.error("\(error.localizedDescription)")
      await ProgressHUD.failed(error, interaction: false, delay: 3)
    }
  }

  func downloadInputSchema(_ id: CKRecord.ID, dst: URL) async throws {
    do {
      await ProgressHUD.animate("下载中……", AnimationType.circleRotateChase)
      let record = try await CloudKitHelper.shared.getRecord(id: id)
      if let asset = record.value(forKey: "data") as? CKAsset, let zipURL = asset.fileURL {
        do {
          let fm = FileManager.default
          if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
          }
          try fm.copyItem(at: zipURL, to: dst)
        } catch {
          Logger.statistics.error("\(error.localizedDescription)")
          throw error
        }
      }
    } catch {
      Logger.statistics.error("\(error.localizedDescription)")
      throw error
    }
  }

  func uploadInputSchema(title: String, author: String, description: String, fileURL: URL) async {
    uploadInputSchemaConfirmSubject.send { [unowned self] in
      Task {
        do {
          await ProgressHUD.animate("方案上传中……", interaction: false)
          let fileInfo = try FileManager.default.attributesOfItem(atPath: fileURL.path)
          if let fileSize = fileInfo[FileAttributeKey.size] as? Int {
            if fileSize > Self.maxFileSize {
              await ProgressHUD.error("方案文件不能超过 50 MB", interaction: false, delay: 1.5)
              return
            }
          } else {
            await ProgressHUD.error("未能获取上传方案文件信息", interaction: false, delay: 1.5)
            return
          }

          let record = CKRecord(recordType: CloudKitHelper.inputSchemaRecordTypeName)
          record.setValue(title, forKey: "title")
          record.setValue(author, forKey: "author")
          record.setValue(description, forKey: "descriptions")

          let asset = CKAsset(fileURL: fileURL)
          record.setObject(asset, forKey: "data")

          _ = try await CloudKitHelper.shared.saveRecord(record)

          await ProgressHUD.success("方案上传成功……")
          self.presentDocumentPickerSubject.send(.inputSchema)
        } catch {
          Logger.statistics.error("\(error.localizedDescription)")
          await ProgressHUD.error("上传方案失败：\(error.localizedDescription)", interaction: false, delay: 1.5)
        }
      }
    }
  }
}

// MARK: - 本地方案管理

extension InputSchemaViewModel {
  func inputSchemaMenus() -> UIMenu {
    let barButtonMenu = UIMenu(title: "", children: [
      UIAction(
        title: "导入方案",
        image: UIImage(systemName: "square.and.arrow.down"),
        handler: { [unowned self] _ in self.presentDocumentPickerSubject.send(.documentPicker) }
      ),
      UIAction(
        title: "导入词库",
        image: UIImage(systemName: "text.badge.plus"),
        handler: { [unowned self] _ in self.presentDocumentPickerSubject.send(.importUserDict) }
      ),
      UIAction(
        title: "方案下载",
        image: UIImage(systemName: "icloud.and.arrow.down"),
        handler: { [unowned self] _ in self.presentDocumentPickerSubject.send(.remoteInputSchema) }
      ),
      UIAction(
        title: "下载语法模型",
        image: UIImage(systemName: "arrow.down.doc"),
        handler: { [unowned self] _ in self.presentDocumentPickerSubject.send(.remoteGrammarModel) }
      ),
      UIAction(
        title: "共享方案库",
        image: UIImage(systemName: "globe"),
        handler: { [unowned self] _ in self.presentDocumentPickerSubject.send(.downloadCloudInputSchema) }
      ),
    ])
    return barButtonMenu
  }

  /// 取消当前进行中的远程下载任务（解压/部署阶段不响应取消）
  @MainActor
  public func cancelActiveRemoteDownload() {
    activeRemoteDownloadService?.cancel()
  }

  /// 下载远程输入方案并安装部署（支持万象 Pure、雾凇拼音等第三方源）
  @MainActor
  public func downloadAndInstallRemoteInputSchema(
    _ item: RemoteResourceItem,
    installType: InstallType
  ) async {
    guard !isRemoteOperationInProgress else {
      ProgressHUD.banner("提示", "当前已有下载任务正在进行中", delay: 2)
      return
    }
    isRemoteOperationInProgress = true
    let downloader = RemoteResourceDownloadService()
    activeRemoteDownloadService = downloader
    remoteDownloadStateSubject.send(
      .downloading(name: item.name, progress: nil, bytesWritten: 0, bytesExpected: NSURLSessionTransferSizeUnknown)
    )
    defer {
      activeRemoteDownloadService = nil
      isRemoteOperationInProgress = false
      remoteDownloadStateSubject.send(.idle)
    }

    do {
      let downloaded = try await downloader.download(item: item) { [weak self] progress, written, expected in
        DispatchQueue.main.async {
          self?.remoteDownloadStateSubject.send(
            .downloading(name: item.name, progress: progress, bytesWritten: written, bytesExpected: expected)
          )
        }
      }
      // 下载完成进入解压部署阶段，清空 activeRemoteDownloadService 以防止中途取消
      activeRemoteDownloadService = nil
      remoteDownloadStateSubject.send(.processing(message: "方案导入中……"))
      await importZipFile(fileURL: downloaded.localURL, replace: installType == .replace)
    } catch RemoteResourceDownloadService.DownloadError.cancelled {
      Logger.statistics.info("remote input schema download cancelled: \(item.name)")
      ProgressHUD.banner("提示", "已取消下载", delay: 1.5)
    } catch {
      Logger.statistics.error("download remote input schema error: \(error.localizedDescription)")
      ProgressHUD.failed(error.localizedDescription, interaction: false, delay: 3)
    }
  }

  /// 下载远程语法模型（如 wanxiang-lts-zh-hans.gram）到当前 Rime 用户目录根目录
  @MainActor
  public func downloadAndInstallGrammarModel(_ item: RemoteResourceItem) async {
    guard !isRemoteOperationInProgress else {
      ProgressHUD.banner("提示", "当前已有下载任务正在进行中", delay: 2)
      return
    }
    isRemoteOperationInProgress = true
    let downloader = RemoteResourceDownloadService()
    activeRemoteDownloadService = downloader
    remoteDownloadStateSubject.send(
      .downloading(name: item.name, progress: nil, bytesWritten: 0, bytesExpected: NSURLSessionTransferSizeUnknown)
    )
    defer {
      activeRemoteDownloadService = nil
      isRemoteOperationInProgress = false
      remoteDownloadStateSubject.send(.idle)
    }

    do {
      let downloaded = try await downloader.download(item: item) { [weak self] progress, written, expected in
        DispatchQueue.main.async {
          self?.remoteDownloadStateSubject.send(
            .downloading(name: item.name, progress: progress, bytesWritten: written, bytesExpected: expected)
          )
        }
      }
      defer { try? FileManager.default.removeItem(at: downloaded.localURL) }

      activeRemoteDownloadService = nil
      remoteDownloadStateSubject.send(.processing(message: "正在保存语法模型……"))
      ProgressHUD.animate("正在保存语法模型……", AnimationType.circleRotateChase, interaction: false)
      let preferredName = RemoteGrammarModelFileNameResolver.preferredFileName(from: item.downloadURL)
      let fileName = RemoteGrammarModelFileNameResolver.resolvedFileName(
        preferredFileName: preferredName,
        suggestedFilename: downloaded.suggestedFilename,
        fallbackName: item.name
      )
      try await FileManager.default.installGrammarModel(
        from: downloaded.localURL,
        into: FileManager.sandboxUserDataDirectory,
        fileName: fileName
      )
      ProgressHUD.success("下载成功，请重新部署生效", interaction: false, delay: 2)
    } catch RemoteResourceDownloadService.DownloadError.cancelled {
      Logger.statistics.info("remote grammar model download cancelled: \(item.name)")
      ProgressHUD.banner("提示", "已取消下载", delay: 1.5)
    } catch {
      Logger.statistics.error("download grammar model error: \(error.localizedDescription)")
      ProgressHUD.failed(error.localizedDescription, interaction: false, delay: 3)
    }
  }

  func uploadInputSchemaMenus() -> UIMenu {
    let barButtonMenu = UIMenu(title: "", children: [
      UIAction(
        title: "开源方案上传",
        image: UIImage(systemName: "icloud.and.arrow.up"),
        handler: { [unowned self] _ in self.presentDocumentPickerSubject.send(.uploadCloudInputSchema) }
      ),
    ])
    return barButtonMenu
  }

  /// 选择 InputSchema
  func checkboxForInputSchema(_ schema: RimeSchema) async throws {
    let selectSchemas = rimeContext.selectSchemas
    if !selectSchemas.contains(schema) {
      rimeContext.appendSelectSchema(schema)
    } else {
      if selectSchemas.count == 1 {
        throw "需要保留至少一个输入方案。"
      }
      rimeContext.removeSelectSchema(schema)
    }
    reloadTableStateSubject.send(true)
  }

  /// 导入zip文件
  public func importZipFile(fileURL: URL, replace: Bool = false) async {
    Logger.statistics.debug("file.fileName: \(fileURL.path)")

    await ProgressHUD.animate("方案导入中……", AnimationType.circleRotateChase, interaction: false)
    do {
      // 解压方案（自动处理外层包裹目录，例如 GitHub 归档包 `rime-ice-main/`）
      try await FileManager.default.extractInputSchemaArchive(
        fileURL,
        to: FileManager.sandboxUserDataDirectory,
        replace: replace
      )

      var hamsterConfiguration = HamsterAppDependencyContainer.shared.configuration

      await ProgressHUD.animate("方案部署中……", interaction: false)
      try rimeContext.deployment(configuration: &hamsterConfiguration)

      HamsterAppDependencyContainer.shared.configuration = hamsterConfiguration

      // 发布
      reloadTableStateSubject.send(true)
      await ProgressHUD.success("导入成功", interaction: false, delay: 1.5)
    } catch {
      Logger.statistics.debug("zip \(error)")
      await ProgressHUD.failed("导入Zip文件失败, \(error.localizedDescription)")
    }
    try? FileManager.default.removeItem(at: fileURL)
  }
}

public extension InputSchemaViewModel {
  // static let copyright = "云端存储内容均为小海输入用户自主上传，内容立场与小海输入无关，版权归原作者所有，如有侵权，请联系我(morse.hsiao@gmail.com)删除。"
  static let copyright = "开源输入方案均来自：https://github.com/imfuxiao/HamsterInputSchemas 项目，希望将输入方案内置到小海输入的作者，可以提交 PR，或者联系我（morse.hsiao@gmail.com）。"
  // 单位： byte
  static let maxFileSize = 50 * 1024 * 1024
}

// MARK: - 第三方词库导入

public extension InputSchemaViewModel {
  /// 导入第三方词库（Rime `.dict.yaml`、`词 + 拼音` 文本词表，或其 zip 压缩包）。
  /// 流程：解析词条 → 生成用户词典 `user_dict_N.dict.yaml` → 追加到当前方案主词典的 `import_tables` → 重新部署。
  func importUserDict(fileURL: URL) async {
    Logger.statistics.debug("importUserDict file: \(fileURL.path)")
    await ProgressHUD.animate("正在解析词库……", AnimationType.circleRotateChase, interaction: false)
    do {
      let sandboxDir = FileManager.sandboxUserDataDirectory
      let schemaId = rimeContext.currentSchema?.schemaId
        ?? rimeContext.selectSchemas.first?.schemaId
        ?? ""
      let outcome = try await UserDictImporter.importDict(
        sourceURL: fileURL,
        sandboxDir: sandboxDir,
        schemaId: schemaId
      )

      var hamsterConfiguration = HamsterAppDependencyContainer.shared.configuration
      await ProgressHUD.animate("词库部署中……", interaction: false)
      try rimeContext.deployment(configuration: &hamsterConfiguration)
      HamsterAppDependencyContainer.shared.configuration = hamsterConfiguration

      reloadTableStateSubject.send(true)

      var message = "已导入 \(outcome.entryCount) 条"
      if outcome.autoPronouncedCount > 0 {
        message += "（\(outcome.autoPronouncedCount) 条自动注音）"
      }
      if outcome.skippedCount > 0 {
        message += "，跳过 \(outcome.skippedCount) 条无效词条"
      }
      await ProgressHUD.success("词库导入成功：\(message)", interaction: false, delay: 3)
    } catch {
      Logger.statistics.error("importUserDict error: \(error.localizedDescription)")
      await ProgressHUD.failed("词库导入失败：\(error.localizedDescription)", interaction: false, delay: 3.5)
    }
    try? FileManager.default.removeItem(at: fileURL)
  }
}

private struct UserDictImportOutcome {
  let dictName: String
  let mainDictName: String
  let entryCount: Int
  let autoPronouncedCount: Int
  let skippedCount: Int
}

/// 解析第三方词库并挂载到当前方案。
private enum UserDictImporter {
  /// 单次导入的词条上限，避免超大词库撑爆内存与部署时间
  static let maxEntries = 500_000

  private struct Entry {
    let text: String
    let code: String
    let weight: Double?
  }

  private static let toneMap: [Character: Character] = [
    "ā": "a", "á": "a", "ǎ": "a", "à": "a",
    "ē": "e", "é": "e", "ě": "e", "è": "e",
    "ī": "i", "í": "i", "ǐ": "i", "ì": "i",
    "ō": "o", "ó": "o", "ǒ": "o", "ò": "o",
    "ū": "u", "ú": "u", "ǔ": "u", "ù": "u",
    "ü": "v", "ǖ": "v", "ǘ": "v", "ǚ": "v", "ǜ": "v",
    "ń": "n", "ň": "n", "ǹ": "n", "ḿ": "m",
  ]

  static func importDict(sourceURL: URL, sandboxDir: URL, schemaId: String) async throws -> UserDictImportOutcome {
    guard !schemaId.isEmpty else {
      throw "未找到当前输入方案，请先在「输入方案设置」中选择一个方案"
    }
    let fm = FileManager.default
    let tmpRoot = fm.temporaryDirectory
      .appendingPathComponent("UserDictImport-\(UUID().uuidString)", isDirectory: true)
    try FileManager.createDirectory(override: true, dst: tmpRoot)
    defer { try? fm.removeItem(at: tmpRoot) }

    let sourceName = sourceURL.lastPathComponent
    let lowerName = sourceName.lowercased()
    var files: [URL] = []

    if lowerName.hasSuffix(".zip") {
      let unzipDir = tmpRoot.appendingPathComponent("unzipped", isDirectory: true)
      try FileManager.createDirectory(override: true, dst: unzipDir)
      try await fm.unzip(sourceURL, dst: unzipDir)

      var containsSchema = false
      if let enumerator = fm.enumerator(at: unzipDir, includingPropertiesForKeys: [.isRegularFileKey]) {
        for case let url as URL in enumerator {
          let name = url.lastPathComponent
          if name.hasPrefix("._") || name == ".DS_Store" { continue }
          let lower = name.lowercased()
          if lower.hasSuffix(".schema.yaml") || lower == "default.yaml" || lower == "default.custom.yaml" {
            containsSchema = true
          }
          if lower.hasSuffix(".dict.yaml") || lower.hasSuffix(".txt") {
            files.append(url)
          }
        }
      }
      if containsSchema && files.isEmpty {
        throw "这看起来是完整的输入方案包，请改用「导入方案」"
      }
      guard !files.isEmpty else {
        throw "压缩包内没有找到词库文件（需为 .dict.yaml 或 .txt）"
      }
      files.sort { $0.path < $1.path }
    } else if lowerName.hasSuffix(".dict.yaml") || lowerName.hasSuffix(".yaml") || lowerName.hasSuffix(".yml") {
      files = [sourceURL]
    } else if lowerName.hasSuffix(".txt") {
      files = [sourceURL]
    } else {
      throw "不支持的文件类型，请选择 .dict.yaml、.txt 或 .zip 词库文件"
    }

    // 雾凇常用字表（字 → 拼音），用于给「纯词表（无拼音）」自动注音
    let charPinyin = loadCharPinyin(sandboxDir: sandboxDir)

    var entries: [Entry] = []
    var seen = Set<String>()
    var autoCount = 0
    var skipped = 0

    for file in files {
      let content = try readText(file)
      let lower = file.lastPathComponent.lowercased()
      if lower.hasSuffix(".dict.yaml") || lower.hasSuffix(".yaml") || lower.hasSuffix(".yml") {
        let parsed = parseDictYaml(content)
        skipped += parsed.skipped
        for entry in parsed.entries {
          let key = entry.text + "\u{1F}" + entry.code
          if seen.insert(key).inserted { entries.append(entry) }
        }
      } else {
        let parsed = parsePlainText(content, charPinyin: charPinyin)
        autoCount += parsed.autoCount
        skipped += parsed.skipped
        for entry in parsed.entries {
          let key = entry.text + "\u{1F}" + entry.code
          if seen.insert(key).inserted { entries.append(entry) }
        }
      }
    }

    guard !entries.isEmpty else {
      throw "没有解析到有效词条。\n词库需为 Rime 的 .dict.yaml，或每行「词 拼音（可选词频）」的文本；纯词表会按常用字音自动注音，生僻字无法注音的会被跳过。"
    }
    guard entries.count <= maxEntries else {
      throw "词条数 \(entries.count) 超过上限 \(maxEntries)，请拆分词库后分批导入"
    }

    let dictName = nextUserDictName(sandboxDir: sandboxDir)
    let dictFileURL = sandboxDir.appendingPathComponent("\(dictName).dict.yaml")
    let body = buildDictContent(name: dictName, sourceName: sourceName, entries: entries)
    try body.write(to: dictFileURL, atomically: true, encoding: .utf8)

    do {
      let mainDictName = try attachDict(dictName: dictName, schemaId: schemaId, sandboxDir: sandboxDir)
      return UserDictImportOutcome(
        dictName: dictName,
        mainDictName: mainDictName,
        entryCount: entries.count,
        autoPronouncedCount: autoCount,
        skippedCount: skipped
      )
    } catch {
      // 挂载失败时回滚刚写入的词典文件，避免留下未挂载的残留
      try? fm.removeItem(at: dictFileURL)
      throw error
    }
  }

  // MARK: - 解析

  private static func readText(_ url: URL) throws -> String {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let data = try Data(contentsOf: url)
    if let text = String(data: data, encoding: .utf8) { return text }
    if let text = String(data: data, encoding: .utf16) { return text }
    throw "无法读取词库文件（需为 UTF-8 文本）：\(url.lastPathComponent)"
  }

  /// 解析 Rime 词典文件（`...` 之后为词条区）
  private static func parseDictYaml(_ content: String) -> (entries: [Entry], skipped: Int) {
    var entries: [Entry] = []
    var skipped = 0
    let lines = content.components(separatedBy: .newlines)
    let hasBodySeparator = lines.contains { $0.trimmingCharacters(in: .whitespaces) == "..." }
    var inBody = !hasBodySeparator
    for rawLine in lines {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line == "..." { inBody = true; continue }
      guard inBody, !line.isEmpty, !line.hasPrefix("#") else { continue }
      let cols = rawLine.components(separatedBy: "\t")
      guard cols.count >= 2 else { continue }
      let text = cols[0].trimmingCharacters(in: .whitespaces)
      guard !text.isEmpty else { continue }
      guard let code = normalizeCode(cols[1]) else { skipped += 1; continue }
      var weight: Double?
      if cols.count >= 3 {
        weight = Double(cols[2].trimmingCharacters(in: .whitespaces))
      }
      entries.append(Entry(text: text, code: code, weight: weight))
    }
    return (entries, skipped)
  }

  /// 解析纯文本词表：支持「词<Tab>拼音<Tab>词频」、「词 拼音 词频」、纯词列表
  private static func parsePlainText(
    _ content: String,
    charPinyin: [Character: String]
  ) -> (entries: [Entry], autoCount: Int, skipped: Int) {
    var entries: [Entry] = []
    var autoCount = 0
    var skipped = 0

    for rawLine in content.components(separatedBy: .newlines) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") || line == "---" { continue }

      if line.contains("\t") {
        let cols = rawLine.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let text = cols.first, !text.isEmpty else { continue }
        var weight: Double?
        var codeCols = Array(cols.dropFirst())
        if codeCols.count >= 2, let last = codeCols.last, let w = Double(last) {
          weight = w
          codeCols.removeLast()
        }
        if let code = normalizeCode(codeCols.joined(separator: " ")) {
          entries.append(Entry(text: text, code: code, weight: weight))
        } else if let auto = autoCode(for: text, charPinyin: charPinyin) {
          entries.append(Entry(text: text, code: auto, weight: weight))
          autoCount += 1
        } else {
          skipped += 1
        }
        continue
      }

      let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" }).map(String.init)
      guard !tokens.isEmpty else { continue }

      if tokens.count == 1 {
        if let auto = autoCode(for: tokens[0], charPinyin: charPinyin) {
          entries.append(Entry(text: tokens[0], code: auto, weight: nil))
          autoCount += 1
        } else {
          skipped += 1
        }
        continue
      }

      // 第一列是词，后面是拼音（可能带词频）
      let rest = Array(tokens.dropFirst())
      var weight: Double?
      var codeTokens = rest
      if codeTokens.count >= 2, let last = codeTokens.last, let w = Double(last) {
        weight = w
        codeTokens.removeLast()
      }
      if let code = normalizeCode(codeTokens.joined(separator: " ")) {
        entries.append(Entry(text: tokens[0], code: code, weight: weight))
      } else if tokens.allSatisfy({ isCJKCandidate($0) }) {
        // 一行多个纯词（空格分隔），逐个自动注音
        for token in tokens {
          if let auto = autoCode(for: token, charPinyin: charPinyin) {
            entries.append(Entry(text: token, code: auto, weight: nil))
            autoCount += 1
          } else {
            skipped += 1
          }
        }
      } else {
        skipped += 1
      }
    }
    return (entries, autoCount, skipped)
  }

  private static func isCJKCandidate(_ token: String) -> Bool {
    !token.isEmpty && token.unicodeScalars.allSatisfy { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
  }

  /// 用常用字表给词逐字注音（多音字取字表首读音）
  private static func autoCode(for text: String, charPinyin: [Character: String]) -> String? {
    guard !text.isEmpty, !charPinyin.isEmpty else { return nil }
    var syllables: [String] = []
    syllables.reserveCapacity(text.count)
    for ch in text {
      guard let pinyin = charPinyin[ch] else { return nil }
      syllables.append(pinyin)
    }
    return syllables.joined(separator: " ")
  }

  /// 读取 cn_dicts/8105.dict.yaml，得到 字 → 拼音 映射
  private static func loadCharPinyin(sandboxDir: URL) -> [Character: String] {
    let candidates = [
      sandboxDir.appendingPathComponent("cn_dicts/8105.dict.yaml"),
      sandboxDir.appendingPathComponent("8105.dict.yaml"),
    ]
    for url in candidates {
      guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
      var map: [Character: String] = [:]
      var inBody = false
      for rawLine in content.components(separatedBy: .newlines) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line == "..." { inBody = true; continue }
        guard inBody, !line.isEmpty, !line.hasPrefix("#") else { continue }
        let cols = rawLine.components(separatedBy: "\t")
        guard cols.count >= 2 else { continue }
        let chars = Array(cols[0].trimmingCharacters(in: .whitespaces))
        guard chars.count == 1, let first = chars.first else { continue }
        guard let code = normalizeCode(cols[1]), !code.isEmpty else { continue }
        if map[first] == nil { map[first] = code }
      }
      if !map.isEmpty { return map }
    }
    return [:]
  }

  /// 归一化拼音编码：去声调、数字调转分隔、ü→v、压缩空白、只允许 a-z 与 v
  private static func normalizeCode(_ raw: String) -> String? {
    guard !raw.isEmpty else { return nil }
    var out = String()
    out.reserveCapacity(raw.count)
    for ch in raw.lowercased() {
      if let mapped = toneMap[ch] {
        out.append(mapped)
      } else if ch.isNumber {
        out.append(" ")
      } else if ch == " " || ch == "\t" || ch == "'" || ch == "’" || ch == "‘" || ch == "`" || ch == "-" {
        out.append(" ")
      } else if ch.isASCII && ch.isLetter {
        out.append(ch)
      } else {
        return nil
      }
    }
    let tokens = out.split(separator: " ").map(String.init)
    guard !tokens.isEmpty else { return nil }
    return tokens.joined(separator: " ")
  }

  // MARK: - 写入与挂载

  private static func nextUserDictName(sandboxDir: URL) -> String {
    var maxIndex = 0
    let prefix = "user_dict_"
    let suffix = ".dict.yaml"
    if let names = try? FileManager.default.contentsOfDirectory(atPath: sandboxDir.path) {
      for name in names {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { continue }
        let mid = name.dropFirst(prefix.count).dropLast(suffix.count)
        if let n = Int(mid), n > maxIndex { maxIndex = n }
      }
    }
    return "\(prefix)\(maxIndex + 1)"
  }

  private static func buildDictContent(name: String, sourceName: String, entries: [Entry]) -> String {
    let formatter = ISO8601DateFormatter()
    var lines: [String] = []
    lines.reserveCapacity(entries.count + 8)
    lines.append("# 由 Hamster「导入词库」生成，来源：\(sourceName)，时间：\(formatter.string(from: Date()))")
    lines.append("---")
    lines.append("name: \(name)")
    lines.append("version: \"1\"")
    lines.append("sort: by_weight")
    lines.append("...")
    lines.append("")
    for entry in entries {
      if let weight = entry.weight {
        lines.append("\(entry.text)\t\(entry.code)\t\(formatWeight(weight))")
      } else {
        lines.append("\(entry.text)\t\(entry.code)")
      }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private static func formatWeight(_ w: Double) -> String {
    if w == w.rounded() && abs(w) < 1e15 { return String(Int(w)) }
    return String(w)
  }

  /// 找到当前方案的主词典文件，并把 user dict 追加进其 import_tables
  private static func attachDict(dictName: String, schemaId: String, sandboxDir: URL) throws -> String {
    let fm = FileManager.default
    var mainDictName = schemaId
    let schemaURL = sandboxDir.appendingPathComponent("\(schemaId).schema.yaml")
    if let schemaContent = try? String(contentsOf: schemaURL, encoding: .utf8),
       let name = translatorDictionaryName(from: schemaContent)
    {
      mainDictName = name
    }

    let dictURL = sandboxDir.appendingPathComponent("\(mainDictName).dict.yaml")
    guard fm.fileExists(atPath: dictURL.path) else {
      throw "找不到当前方案的词库文件 \(mainDictName).dict.yaml，请先执行一次「重新部署」后再导入"
    }
    let original = try String(contentsOf: dictURL, encoding: .utf8)
    let patched = try patchImportTables(in: original, dictName: dictName)
    if patched != original {
      try patched.write(to: dictURL, atomically: true, encoding: .utf8)
    }
    return mainDictName
  }

  /// 从 schema.yaml 中读取 translator/dictionary 对应的主词典名
  private static func translatorDictionaryName(from schemaContent: String) -> String? {
    let lines = schemaContent.components(separatedBy: .newlines)
    var inTranslator = false
    var translatorIndent = 0
    for rawLine in lines {
      let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
      let indent = rawLine.prefix { $0 == " " || $0 == "\t" }.count
      if trimmed == "translator:" {
        inTranslator = true
        translatorIndent = indent
        continue
      }
      if inTranslator {
        if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
        if indent <= translatorIndent { break }
        if trimmed.hasPrefix("dictionary:") {
          var value = String(trimmed.dropFirst("dictionary:".count))
            .trimmingCharacters(in: .whitespaces)
          if let hash = value.firstIndex(of: "#") {
            value = String(value[..<hash]).trimmingCharacters(in: .whitespaces)
          }
          value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
          if !value.isEmpty { return value }
        }
      }
    }
    return nil
  }

  /// 把 `- dictName` 追加到主词典 yaml 的 import_tables 末尾（幂等）
  private static func patchImportTables(in content: String, dictName: String) throws -> String {
    var lines = content.components(separatedBy: "\n")
    let alreadyAttached = lines.contains { raw in
      let t = raw.trimmingCharacters(in: .whitespaces)
      return t == "- \(dictName)" || t == "- \"\(dictName)\"" || t == "- '\(dictName)'"
    }
    if alreadyAttached { return content }

    if let headerIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "import_tables:" }) {
      let headerIndent = lines[headerIndex].prefix { $0 == " " }.count
      var lastIndex = headerIndex
      var itemIndent = String(repeating: " ", count: headerIndent + 2)
      var i = headerIndex + 1
      while i < lines.count {
        let raw = lines[i]
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { break }
        let indent = raw.prefix { $0 == " " }.count
        let isItem = trimmed.hasPrefix("- ") || trimmed == "-"
        if isItem && indent >= headerIndent {
          if lastIndex == headerIndex {
            itemIndent = String(repeating: " ", count: indent)
          }
          lastIndex = i
          i += 1
          continue
        }
        if trimmed.hasPrefix("#") && indent > headerIndent {
          i += 1
          continue
        }
        break
      }
      lines.insert("\(itemIndent)- \(dictName)", at: lastIndex + 1)
      return lines.joined(separator: "\n")
    }

    if let endIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "..." }) {
      lines.insert("- \(dictName)", at: endIndex)
      lines.insert("import_tables:", at: endIndex)
      return lines.joined(separator: "\n")
    }
    throw "当前方案词库文件格式不支持自动挂载（缺少 import_tables 与 ... 标记）"
  }
}
