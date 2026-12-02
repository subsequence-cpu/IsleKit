import Carbon
import ClipboardPlugin
import DeveloperToolsPlugin
import DockPreviewPlugin
import FinderActionsPlugin
import MousePlugin
import PluginKit
import SwiftUI

private final class ClipPanel: NSPanel, NSWindowDelegate {
  private let previewWidth: CGFloat = 300
  private var previewCard: AnyView?
  private let gap: CGFloat = 10
  private let preview = NSPanel(
    contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)

  override var canBecomeKey: Bool { true }

  func prepare(on screen: NSScreen) {
    delegate = self
    preview.title = "内容预览"
    preview.isOpaque = false
    preview.backgroundColor = .clear
    preview.hasShadow = true
    preview.ignoresMouseEvents = true
    preview.isMovable = false
    preview.isReleasedWhenClosed = false
    preview.level = level
    preview.collectionBehavior = collectionBehavior
    let area = screen.visibleFrame
    let height = min(frame.height, area.height)
    let width = min(frame.width, area.width * 0.55)
    setFrame(NSRect(x: area.midX - width / 2, y: area.midY - height / 2,
                    width: width, height: height), display: false)
  }

  func updatePreview(_ content: AnyView?) {
    previewCard = content
    guard content != nil else {
      if preview.parent != nil { removeChildWindow(preview) }
      preview.orderOut(nil)
      preview.contentViewController = nil
      preview.contentView = nil
      return
    }
    positionPreview()
    if preview.parent == nil { addChildWindow(preview, ordered: .above) }
  }

  private func positionPreview() {
    guard let card = previewCard, let area = screen?.visibleFrame else { return }
    let right = area.maxX - frame.maxX - gap
    let left = frame.minX - area.minX - gap
    let useRight = right >= previewWidth || right >= left
    let width = min(previewWidth, max(180, useRight ? right : left), area.width)
    let x = useRight ? frame.maxX + gap : frame.minX - gap - width
    let root = card.frame(width: width).fixedSize(horizontal: false, vertical: true)
    let host: NSHostingController<AnyView>
    if let existing = preview.contentViewController as? NSHostingController<AnyView> {
      host = existing
      host.rootView = AnyView(root)
    } else {
      host = NSHostingController(rootView: AnyView(root))
      host.sizingOptions = []
      preview.contentViewController = host
    }
    let height = min(ceil(host.sizeThatFits(in: NSSize(width: width, height: area.height)).height), area.height)
    let pointer = NSEvent.mouseLocation
    let top = frame.contains(pointer) ? pointer.y + 18 : frame.maxY - 72
    let origin = NSPoint(x: min(max(x, area.minX), area.maxX - width),
                         y: min(max(top - height, area.minY), area.maxY - height))
    preview.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
  }

  func windowDidMove(_ notification: Notification) {
    if preview.parent != nil { positionPreview() }
  }

  func windowDidResize(_ notification: Notification) {
    if preview.parent != nil { positionPreview() }
  }

  func windowWillClose(_ notification: Notification) {
    updatePreview(nil)
    contentView = nil
  }
}

@MainActor final class Desktop: ObservableObject {
  let clipboard = Clipboard(), finder = FinderActions()
  let mouse = Mouse(), dockPreview = DockPreview()
  let registry: PluginRegistry
  @Published var route = "home"
  @Published var query = ""
  @Published var searchFocus = 0
  @Published var shortcutError = ""
  private var handler: EventHandlerRef?
  private var hotkeys: [UInt32: EventHotKeyRef] = [:]
  @Published var launcherKey = Shortcut.saved(1)
  @Published var clipboardKey = Shortcut.saved(2)
  private var panel: ClipPanel?
  var openWindow: (() -> Void)?

  init() { registry = PluginRegistry([DeveloperTools(), clipboard, finder, mouse, dockPreview]) }

  func hasPluginSettings(_ id: String) -> Bool { id == mouse.id || id == dockPreview.id }

  func go(_ id: String) {
    query = ""
    if registry.owner(of: id) != nil {
      route = id
      registry.record(id)
    } else if ["home", "plugins", "settings"].contains(id) || hasPluginSettings(id)
      || registry.enabled.contains(id)
    {
      route = id
    } else {
      route = "home"
    }
  }
  func toggle(_ plugin: any IslandPlugin) {
    let active = route == plugin.id || registry.owner(of: route)?.id == plugin.id
    registry.toggle(plugin)
    if !registry.enabled.contains(plugin.id) {
      if active && !hasPluginSettings(plugin.id) { go("home") }
      if plugin.id == clipboard.id { panel?.close() }
    }
    if plugin.id == clipboard.id { registerHotkeys() }
  }
  func show(search: Bool = false) {
    openWindow?()
    NSApp.activate(ignoringOtherApps: true)
    if search {
      go("home")
      searchFocus += 1
    }
  }
  func showClipboard() {
    guard registry.enabled.contains(clipboard.id) else { return }
    if panel?.isVisible == true {
      panel?.close()
      return
    }
    if panel == nil {
      let window = ClipPanel(
        contentRect: .init(x: 0, y: 0, width: 530, height: 600),
        styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered,
        defer: false)
      window.title = "岛匣 · 剪贴板"
      window.level = .floating
      window.isReleasedWhenClosed = false
      window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
      if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
        window.prepare(on: screen)
      }
      panel = window
    }
    guard let panel else { return }
    let list = clipboard.panel(in: panel) { [weak panel] in panel?.updatePreview($0) }
    let frame = panel.frame
    panel.contentView = NSHostingView(rootView: list.padding(8).background(WindowEditingDismissal()))
    panel.setFrame(frame, display: false)
    panel.makeKeyAndOrderFront(nil)
  }
  func registerHotkeys() {
    for hotkey in hotkeys.values { UnregisterEventHotKey(hotkey) }
    hotkeys.removeAll()
    shortcutError = ""
    if handler == nil {
      var spec = EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
      let status = InstallEventHandler(
        GetApplicationEventTarget(),
        { _, event, ref in
          guard let ref, let event else { return OSStatus(eventNotHandledErr) }
          var key = EventHotKeyID()
          let err = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &key)
          guard err == noErr, key.signature == 0x4953_4C45 else {
            return OSStatus(eventNotHandledErr)
          }
          let model = Unmanaged<Desktop>.fromOpaque(ref).takeUnretainedValue()
          MainActor.assumeIsolated {
            if key.id == 1 { model.show(search: true) } else { model.showClipboard() }
          }
          return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
      guard status == noErr else {
        shortcutError = "快捷键处理器注册失败（\(status)）"
        return
      }
    }
    _ = install(launcherKey, id: 1)
    if registry.enabled.contains(clipboard.id) { _ = install(clipboardKey, id: 2) }
  }

  private func install(_ key: Shortcut, id: UInt32) -> Bool {
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(
      key.code, key.modifiers, EventHotKeyID(signature: 0x4953_4C45, id: id),
      GetApplicationEventTarget(), 0, &ref)
    guard status == noErr, let ref else {
      shortcutError = "\(key.label) 无法注册，可能已被占用（\(status)）"
      return false
    }
    if let old = hotkeys.updateValue(ref, forKey: id) { UnregisterEventHotKey(old) }
    return true
  }

  func changeShortcut(_ value: Shortcut, id: UInt32) {
    let current = id == 1 ? launcherKey : clipboardKey
    let other = id == 1 ? clipboardKey : launcherKey
    if current.code == value.code && current.modifiers == value.modifiers { return }
    guard other.code != value.code || other.modifiers != value.modifiers else {
      shortcutError = "两个全局快捷键需要各自的组合"
      return
    }
    guard install(value, id: id) else { return }
    if id == 1 {
      launcherKey = value
    } else {
      clipboardKey = value
      if !registry.enabled.contains(clipboard.id), let ref = hotkeys.removeValue(forKey: id) {
        UnregisterEventHotKey(ref)
      }
    }
    UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: "shortcut.\(id)")
    shortcutError = ""
  }
}
