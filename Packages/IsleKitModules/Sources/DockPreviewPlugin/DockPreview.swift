import AppKit
import ApplicationServices
import PluginKit
@preconcurrency import ScreenCaptureKit
import SwiftUI

private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var result: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
  return result
}

private func bounds(_ element: AXUIElement) -> CGRect? {
  guard let p = attribute(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
    let s = attribute(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
  var point = CGPoint.zero, size = CGSize.zero
  guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
    AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
  return CGRect(origin: point, size: size)
}

private struct PreviewWindow: Identifiable {
  let id: CGWindowID
  let element: AXUIElement?
  let title: String
  let shareable: Bool
  var image: CGImage?
}

private struct SystemWindow {
  let id: CGWindowID
  let title: String
  let frame: CGRect
  let layer: Int
  let onScreen: Bool
  let shareable: Bool

  static func list(pid: pid_t, visibleOnly: Bool) -> [Self] {
    let options: CGWindowListOption = visibleOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.excludeDesktopElements]
    let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    return info.compactMap { entry in
      guard entry[kCGWindowOwnerPID as String] as? pid_t == pid,
        let id = entry[kCGWindowNumber as String] as? CGWindowID,
        let layer = entry[kCGWindowLayer as String] as? Int,
        let rect = entry[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: rect), !frame.isEmpty else { return nil }
      return Self(id: id, title: entry[kCGWindowName as String] as? String ?? "", frame: frame,
        layer: layer, onScreen: entry[kCGWindowIsOnscreen as String] as? Bool == true,
        shareable: (entry[kCGWindowSharingState as String] as? Int ?? 0) != 0)
    }
  }


}

private func accessibilityWindows(_ pid: pid_t) -> [AXUIElement] {
  let owner = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(owner, 0.25)
  return attribute(owner, kAXWindowsAttribute) as? [AXUIElement] ?? []
}

@MainActor public final class DockPreview: ObservableObject, IslandPlugin {
  public let id = "dock-preview", title = "程序坞预览", icon = "dock-preview"
  public let summary = "悬停查看应用窗口，点选缩略图切换。"
  private let defaults: UserDefaults
  @Published var preferences: PreviewPreferences {
    didSet {
      if let data = try? JSONEncoder().encode(preferences) {
        defaults.set(data, forKey: "dockPreview.preferences")
      }
      thumbnails.removeAllObjects()
      hide()
    }
  }

  public init(defaults: UserDefaults = .standard) {
    thumbnails.countLimit = 64
    self.defaults = defaults
    preferences = defaults.data(forKey: "dockPreview.preferences").flatMap {
      try? JSONDecoder().decode(PreviewPreferences.self, from: $0)
    } ?? PreviewPreferences()
  }
  private var selection: Task<Void, Never>?
  private let thumbnails = NSCache<NSString, CGImage>()
  private var monitor: Task<Void, Never>?
  private var captures: Task<Void, Never>?
  private var panel: NSPanel?
  private var target: NSRunningApplication?
  private var anchor = CGRect.zero
  private var since = Date.distantPast
  private var lastHit = Date.distantPast
  private var attempts = 0
  @Published fileprivate var failedWindow: CGWindowID?
  @Published fileprivate var windows: [PreviewWindow] = []

  public func setEnabled(_ enabled: Bool) {
    selection?.cancel()
    thumbnails.removeAllObjects()
    monitor?.cancel()
    monitor = nil
    hide()
    guard enabled else { return }
    monitor = Task { [weak self] in
      while !Task.isCancelled {
        self?.tick()
        do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
      }
    }
  }

  private func hide() {
    selection?.cancel()
    failedWindow = nil
    captures?.cancel()
    captures = nil
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
    windows = []
    target = nil
    attempts = 0
  }

  private func tick() {
    let point = NSEvent.mouseLocation
    if let panel, panel.frame.contains(point), target?.isTerminated == false { return }
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }),
      min(point.x - screen.frame.minX, screen.frame.maxX - point.x, point.y - screen.frame.minY) < 160,
      AXIsProcessTrusted(), let hit = dockItem(at: point) else {
      if target != nil && Date().timeIntervalSince(lastHit) > 0.38 { hide() }
      return
    }
    if let id = hit.app.bundleIdentifier, preferences.excludedApps[id] != nil {
      if target != nil { hide() }
      return
    }
    lastHit = Date()
    if target != hit.app || (!anchor.intersects(hit.frame) && !anchor.isEmpty) {
      hide()
      target = hit.app
      since = lastHit
    }
    anchor = hit.frame
    if panel == nil && attempts < 3 && lastHit.timeIntervalSince(since) >= preferences.delay / 1000 + Double(attempts) * 0.6 {
      attempts += 1
      show(hit.app, screen: screen)
    }
  }

  private func dockItem(at point: CGPoint) -> (app: NSRunningApplication, frame: CGRect)? {
    guard let primary = NSScreen.screens.first else { return nil }
    var hit: AXUIElement?
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.12)
    guard AXUIElementCopyElementAtPosition(system, Float(point.x),
      Float(primary.frame.maxY - point.y), &hit) == .success else { return nil }
    var pid: pid_t = 0
    guard let element = hit, AXUIElementGetPid(element, &pid) == .success,
      NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" else { return nil }
    // The Dock may return a child of the tile while the icon is magnified.
    for _ in 0..<4 {
      guard let tile = hit else { break }
      if attribute(tile, kAXSubroleAttribute) as? String == "AXApplicationDockItem",
        let url = attribute(tile, kAXURLAttribute) as? URL, let rect = bounds(tile) {
        let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        let path = url.standardizedFileURL.path
        var matches = running.filter { $0.bundleURL?.standardizedFileURL.path == path }
        if matches.isEmpty, let identifier = Bundle(url: url)?.bundleIdentifier {
          matches = running.filter { $0.bundleIdentifier == identifier }
        }
        guard matches.count == 1, let app = matches.first else { return nil }
        return (app, CGRect(x: rect.minX, y: primary.frame.maxY - rect.maxY,
          width: rect.width, height: rect.height))
      }
      guard let parent = attribute(tile, kAXParentAttribute),
        CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
      hit = (parent as! AXUIElement)
    }
    return nil
  }

  private func show(_ app: NSRunningApplication, screen: NSScreen) {
    let system = SystemWindow.list(pid: app.processIdentifier, visibleOnly: preferences.visibleOnly)
    let handles = accessibilityWindows(app.processIdentifier)
    var elements: [CGWindowID: AXUIElement] = [:]
    for handle in handles {
      if let id = WindowServer.number(handle) {
        elements[id] = handle
      } else if let frame = bounds(handle) {
        // Older systems may not expose the AX window number.
        let title = attribute(handle, kAXTitleAttribute) as? String
        let matches = system.filter { $0.frame == frame && $0.title == title }
        if matches.count == 1 { elements[matches[0].id] = handle }
      }
    }
    let mayCapture = preferences.thumbnails && CGPreflightScreenCaptureAccess()
    windows = system.compactMap { window in
      let element = elements[window.id]
      let minimized = element.flatMap { attribute($0, kAXMinimizedAttribute) as? Bool } == true
      if preferences.visibleOnly && (!window.onScreen || minimized) { return nil }
      let subrole = element.flatMap { attribute($0, kAXSubroleAttribute) as? String }
      let document = subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole
      let spaces = WindowServer.spaces(window.id)
      // Fullscreen mirrors can be ordered on every Space alongside the actual document.
      guard window.layer == 0 || (document && spaces?.count == 1),
        minimized || (spaces?.isEmpty != true && (WindowServer.ordered(window.id) != false || (app.isHidden && document))),
        document || (!window.title.isEmpty && window.frame.height >= 64) else { return nil }
      let key = cacheKey(app.processIdentifier, window.id)
      let image = mayCapture && window.shareable ? thumbnails.object(forKey: key) : nil
      return PreviewWindow(id: window.id, element: element,
        title: element.flatMap { attribute($0, kAXTitleAttribute) as? String } ?? window.title,
        shareable: window.shareable, image: image)
    }
    if preferences.alphabetical {
      windows.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    guard !windows.isEmpty else { return }
    let area = screen.visibleFrame.insetBy(dx: 6, dy: 6)
    let size = CGSize(width: min(area.width, CGFloat(windows.count) * (preferences.size.width + 8) + 16), height: preferences.size.height + 52)
    let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.level = .popUpMenu
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    let origin = Self.panelOrigin(anchor: anchor, size: size, display: screen.frame, area: area)
    panel.contentView = PreviewHostingView(rootView: PreviewStrip(plugin: self, app: app))
    panel.setFrame(CGRect(origin: origin, size: size), display: true)
    self.panel = panel
    panel.orderFrontRegardless()
    if mayCapture {
      captures = Task { [weak self] in await self?.loadImages(pid: app.processIdentifier) }
    }
  }

  static func panelOrigin(anchor: CGRect, size: CGSize, display: CGRect, area: CGRect) -> CGPoint {
    let bottom = anchor.midY - display.minY
    let left = anchor.midX - display.minX
    let right = display.maxX - anchor.midX
    var origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + 4)
    if min(left, right) < bottom {
      origin.x = left < right ? anchor.maxX + 4 : anchor.minX - size.width - 4
      origin.y = anchor.midY - size.height / 2
    }
    origin.x = max(area.minX, min(origin.x, area.maxX - size.width))
    origin.y = max(area.minY, min(origin.y, area.maxY - size.height))
    return origin
  }

  private func cacheKey(_ pid: pid_t, _ id: CGWindowID) -> NSString { "\(pid)/\(id)" as NSString }

  private func loadImages(pid: pid_t) async {
    guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
      !Task.isCancelled else { return }
    let candidates = content.windows.filter { $0.owningApplication?.processID == pid }
    let width = preferences.size.width * 2, height = preferences.size.height * 2
    for row in windows where row.shareable {
      guard !Task.isCancelled else { return }
      guard let match = candidates.first(where: { $0.windowID == row.id }) else { continue }
      let windowID = row.id
      let snapshot = await Task.detached(priority: .userInitiated) {
        WindowServer.thumbnail(windowID, width: width, height: height)
      }.value
      guard !Task.isCancelled else { return }
      let image: CGImage?
      if let snapshot {
        image = snapshot
      } else if #available(macOS 14, *) {
        let config = SCStreamConfiguration()
        let scale = min(1, (preferences.size.width * 2) / max(1, match.frame.width), (preferences.size.height * 2) / max(1, match.frame.height))
        config.width = max(1, Int(match.frame.width * scale))
        config.height = max(1, Int(match.frame.height * scale))
        config.showsCursor = false
        image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: match), configuration: config)
      } else {
        image = CGWindowListCreateImage(.null, .optionIncludingWindow, match.windowID, [.boundsIgnoreFraming, .nominalResolution])
      }
      guard !Task.isCancelled, let index = windows.firstIndex(where: { $0.id == row.id }) else { return }
      if let image {
        thumbnails.setObject(image, forKey: cacheKey(pid, row.id))
        windows[index].image = image
      }
    }
  }

  fileprivate func select(_ row: PreviewWindow) {
    guard let app = target else { return }
    selection?.cancel()
    failedWindow = nil
    selection = Task {
      let success = await focus(row, app: app)
      guard !Task.isCancelled, target == app else { return }
      if success { hide() } else { failedWindow = row.id }
    }
  }

  private func focus(_ row: PreviewWindow, app: NSRunningApplication) async -> Bool {
    let pid = app.processIdentifier
    let inventory = SystemWindow.list(pid: pid, visibleOnly: false)
    guard !Task.isCancelled, !app.isTerminated, let live = inventory.first(where: { $0.id == row.id }) else { return false }
    if app.isHidden { app.unhide() }
    let started = ProcessInfo.processInfo.systemUptime
    let pending = selection
    let input = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { event in
      if event.timestamp > started { pending?.cancel() }
    }
    defer { if let input { NSEvent.removeMonitor(input) } }
    let owner = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(owner, 0.25)
    let known = Set(windows.map(\.id))
    let single = known.count == 1 && !inventory.contains {
      $0.id != row.id && $0.layer == 0 && !$0.title.isEmpty && $0.frame.height >= 64 && WindowServer.ordered($0.id) == true
    }
    let exact = row.element ?? accessibilityWindows(pid).first { WindowServer.number($0) == row.id }
    if let exact, attribute(exact, kAXMinimizedAttribute) as? Bool == true {
      AXUIElementSetAttributeValue(exact, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    var requestedProject = false
    if !single && app.bundleIdentifier == "com.microsoft.VSCode" {
      let liveTitles = inventory.filter { known.contains($0.id) }.map(\.title)
      requestedProject = VSCodeProject.focus(title: live.title, liveTitles: liveTitles, app: app)
      guard !Task.isCancelled, !app.isTerminated else { return false }
    }
    if !requestedProject {
      // The owner's Window menu can select an off-Space document that AXWindows omits.
      let menuSelected = !live.onScreen && !single && selectWindowMenuItem(row, owner: owner, inventory: inventory)
      if single {
        app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
      } else if menuSelected {
        if !app.isActive { app.activate(options: [.activateIgnoringOtherApps]) }
      } else {
        if let exact {
          AXUIElementSetAttributeValue(exact, kAXMainAttribute as CFString, kCFBooleanTrue)
          AXUIElementPerformAction(exact, kAXRaiseAction as CFString)
        }
        _ = WindowServer.raise(row.id, pid: pid)
      }
    }
    for _ in 0..<(requestedProject ? 36 : 12) {
      guard !Task.isCancelled, !app.isTerminated else { return false }
      let visible = SystemWindow.list(pid: pid, visibleOnly: true)
      if visible.contains(where: { $0.id == row.id }) {
        if app.isActive, let focused = attribute(owner, kAXFocusedWindowAttribute),
          CFGetTypeID(focused) == AXUIElementGetTypeID(), let id = WindowServer.number(focused as! AXUIElement) {
          if id == row.id { return true }
        } else if app.isActive, visible.first(where: { known.contains($0.id) })?.id == row.id {
          return true
        }
        if !requestedProject {
          if let window = exact ?? accessibilityWindows(pid).first(where: { WindowServer.number($0) == row.id }) {
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
          }
          _ = WindowServer.raise(row.id, pid: pid)
        }
      }
      try? await Task.sleep(for: .milliseconds(85))
    }
    return false
  }

  private func selectWindowMenuItem(_ row: PreviewWindow, owner: AXUIElement, inventory: [SystemWindow]) -> Bool {
    func children(_ element: AXUIElement) -> [AXUIElement] {
      attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    guard let bar = attribute(owner, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
    let nativeName = Bundle(for: NSApplication.self).localizedString(forKey: "Window", value: "Window", table: "MenuCommands")
    let names = [nativeName, "Window", "窗口", "视窗", "視窗", "ウインドウ", "Fenster", "Fenêtre"]
    guard let item = children(bar as! AXUIElement).first(where: { names.contains(attribute($0, kAXTitleAttribute) as? String ?? "") }),
      let menu = children(item).first else { return false }
    let items = children(menu)
    for entry in items {
      if let linked = attribute(entry, kAXMenuItemPrimaryUIElementAttribute),
        CFGetTypeID(linked) == AXUIElementGetTypeID(), WindowServer.number(linked as! AXUIElement) == row.id {
        return AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success
      }
    }
    // AppKit appends document entries after a separator. Avoid ordinary commands and ambiguous titles.
    let docs = inventory.filter { !$0.title.isEmpty && $0.frame.height >= 64 && WindowServer.ordered($0.id) != false }
    guard let title = docs.first(where: { $0.id == row.id })?.title,
      docs.filter({ $0.title == title }).count == 1,
      let separator = items.lastIndex(where: {
        (attribute($0, kAXTitleAttribute) as? String ?? "").isEmpty && children($0).isEmpty
      }) else { return false }
    let section = items.suffix(from: items.index(after: separator))
    let titles = Set(docs.map(\.title))
    let entries = section.map { attribute($0, kAXTitleAttribute) as? String ?? "" }
    guard entries.allSatisfy(titles.contains), entries.filter({ $0 == title }).count == 1,
      let index = entries.firstIndex(of: title) else { return false }
    return AXUIElementPerformAction(section[section.startIndex + index], kAXPressAction as CFString) == .success
  }

  public func page(command: String?) -> AnyView { AnyView(PreviewSettings(plugin: self)) }
}

private final class PreviewHostingView: NSHostingView<PreviewStrip> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct PreviewStrip: View {
  @ObservedObject var plugin: DockPreview
  let app: NSRunningApplication
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: 8) {
        ForEach(plugin.windows) { row in
          Button { plugin.select(row) } label: {
            VStack(spacing: 5) {
              Group {
                if let image = row.image {
                  Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else if let icon = app.icon {
                  Image(nsImage: icon).resizable().scaledToFit().frame(width: 36, height: 36)
                }
              }.frame(width: plugin.preferences.size.width, height: plugin.preferences.size.height)
              Text(plugin.failedWindow == row.id ? "未能切换到此窗口" : (row.title.isEmpty ? (app.localizedName ?? "窗口") : row.title))
                .font(.caption).lineLimit(1).frame(width: plugin.preferences.size.width - 4)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      }.padding(10)
    }.frame(maxHeight: .infinity).background {
      RoundedRectangle(cornerRadius: 12).fill(.regularMaterial)
        .opacity(reduceTransparency ? 1 : plugin.preferences.opacity)
    }
  }
}
