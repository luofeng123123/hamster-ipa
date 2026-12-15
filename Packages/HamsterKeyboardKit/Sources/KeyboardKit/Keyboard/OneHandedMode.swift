//
//  OneHandedMode.swift
//  KeyboardKit
//
//  单手模式
//

import Foundation

/**
 单手模式

 类似 iOS 自带键盘的单手操作：键盘整体缩放为约 75% 宽度，
 并靠左（左手模式）或靠右（右手模式）显示，方便单手握持手机时用拇指输入。
 */
public enum OneHandedMode: String, CaseIterable, Codable {
  /// 关闭，键盘全宽居中显示
  case none

  /// 左手模式：键盘靠左显示，方便左手拇指操作
  case left

  /// 右手模式：键盘靠右显示，方便右手拇指操作
  case right

  /// 是否处于单手模式（非关闭状态）
  public var isEnabled: Bool {
    self != .none
  }

  /// 下一个模式：关闭 -> 左手 -> 右手 -> 关闭
  public var next: OneHandedMode {
    switch self {
    case .none: return .left
    case .left: return .right
    case .right: return .none
    }
  }

  /// 模式名称
  public var title: String {
    switch self {
    case .none: return "居中"
    case .left: return "左手"
    case .right: return "右手"
    }
  }
}
