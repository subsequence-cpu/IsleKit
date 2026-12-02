import AppKit
import PluginKit
import SwiftUI
import UniformTypeIdentifiers

enum PreviewSize: String, Codable, CaseIterable {
  case small, medium, large
  var width: CGFloat {
    switch self { case .small: 116; case .medium: 156; case .large: 216 }
  }
  var height: CGFloat { (width * 9 / 16).rounded() }
  var label: String {
    switch self { case .small: "小"; case .medium: "中"; case .large: "大" }
  }
}

struct PreviewPreferences: Codable, Equatable {
  var delay = 280.0
  var size = PreviewSize.medium
  var opacity = 1.0
  var thumbnails = true
  var visibleOnly = false
  var alphabetical = false
  var excludedApps: [String: String] = [:]
}

struct PreviewSettings: View {
  @ObservedObject var plugin: DockPreview
  @ViewState private var accessibility = AXIsProcessTrusted()
  @ViewState private var recording = CGPreflightScreenCaptureAccess()
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    Form {
      Section("悬停预览") {
        LabeledContent("显示延迟") {
          Slider(value: $plugin.preferences.delay, in: 0...1500, step: 10)
            .frame(maxWidth: 220).accessibilityLabel("显示延迟")
          Text("\(Int(plugin.preferences.delay)) ms").monospacedDigit().frame(width: 65, alignment: .trailing)
        }
        LabeledContent("预览大小") {
          Picker("预览大小", selection: $plugin.preferences.size) {
            ForEach(PreviewSize.allCases, id: \.self) { Text($0.label).tag($0) }
          }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        LabeledContent("背景不透明度") {
          Slider(value: $plugin.preferences.opacity, in: 0.3...1, step: 0.05)
            .frame(maxWidth: 220).accessibilityLabel("背景不透明度")
          Text((reduceTransparency ? 1 : plugin.preferences.opacity).formatted(.percent))
            .monospacedDigit().frame(width: 65, alignment: .trailing)
        }.disabled(reduceTransparency)
        Toggle("显示窗口缩略图", isOn: $plugin.preferences.thumbnails)
      }
      Section("窗口") {
        Toggle("仅显示当前桌面可见窗口", isOn: $plugin.preferences.visibleOnly)
        Toggle("按窗口标题排序", isOn: $plugin.preferences.alphabetical)
      }
      Section("排除的应用") {
        ForEach(plugin.preferences.excludedApps.keys.sorted(), id: \.self) { id in
          LabeledContent(plugin.preferences.excludedApps[id] ?? id) {
            Button("移除") { plugin.preferences.excludedApps.removeValue(forKey: id) }
          }.help(id)
        }
        Button("添加应用…") {
          let panel = NSOpenPanel()
          panel.directoryURL = URL(fileURLWithPath: "/Applications")
          panel.allowedContentTypes = [.applicationBundle]
          panel.allowsMultipleSelection = true
          if panel.runModal() == .OK {
            for url in panel.urls {
              if let id = Bundle(url: url)?.bundleIdentifier {
                plugin.preferences.excludedApps[id] = url.deletingPathExtension().lastPathComponent
              }
            }
          }
        }
      }
      Section("系统权限") {
        Button(accessibility ? "辅助功能已授权" : "开启辅助功能") {
          _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
          openPane("Accessibility")
        }.disabled(accessibility)
        if plugin.preferences.thumbnails {
          Button(recording ? "窗口缩略图已授权" : "允许录屏以显示缩略图") {
            if !CGRequestScreenCaptureAccess() { openPane("ScreenCapture") }
            recording = CGPreflightScreenCaptureAccess()
          }.disabled(recording)
        }
      }
    }.formStyle(.grouped).toggleStyle(.switch)
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        accessibility = AXIsProcessTrusted()
        recording = CGPreflightScreenCaptureAccess()
      }
  }

  private func openPane(_ name: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + name) {
      NSWorkspace.shared.open(url)
    }
  }
}
