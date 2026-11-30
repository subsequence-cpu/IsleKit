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
  let id = UUID()
  let element: AXUIElement
  let title: String
  let frame: CGRect?
  var image: CGImage?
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
      hide()
    }
  }

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    preferences = defaults.data(forKey: "dockPreview.preferences").flatMap {
      try? JSONDecoder().decode(PreviewPreferences.self, from: $0)
    } ?? PreviewPreferences()
  }
  private var monitor: Task<Void, Never>?
  private var captures: Task<Void, Never>?
  private var panel: NSPanel?
  private var target: NSRunningApplication?
  private var anchor = CGRect.zero
  private var since = Date.distantPast
  private var lastHit = Date.distantPast
  private var attempted = false
  @Published fileprivate var windows: [PreviewWindow] = []

  public func setEnabled(_ enabled: Bool) {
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
    captures?.cancel()
    captures = nil
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
    windows = []
    target = nil
    attempted = false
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
    if !attempted && lastHit.timeIntervalSince(since) >= preferences.delay / 1000 {
      attempted = true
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
        let matches = NSWorkspace.shared.runningApplications.filter {
          $0.bundleURL?.standardizedFileURL.path == url.standardizedFileURL.path && !$0.isTerminated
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
    let owner = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(owner, 0.15)
    let handles = attribute(owner, kAXWindowsAttribute) as? [AXUIElement] ?? []
    windows = handles.filter { attribute($0, kAXRoleAttribute) as? String == kAXWindowRole }
      .map { PreviewWindow(element: $0, title: attribute($0, kAXTitleAttribute) as? String ?? "", frame: bounds($0)) }
    if preferences.visibleOnly {
      let visible = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []).filter {
          $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier && $0[kCGWindowLayer as String] as? Int == 0
        }
      let all = windows
      windows = all.filter { row in
        guard attribute(row.element, kAXMinimizedAttribute) as? Bool != true, let frame = row.frame else { return false }
        return visible.contains { entry in
          guard let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
            CGRect(dictionaryRepresentation: bounds) == frame else { return false }
          let title = entry[kCGWindowName as String] as? String
          if let title, !title.isEmpty, title != row.title { return false }
          return all.filter { $0.frame == frame && (title?.isEmpty != false || $0.title == title) }.count == 1
        }
      }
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
    panel.contentView = NSHostingView(rootView: PreviewStrip(plugin: self, app: app))
    panel.setFrame(CGRect(origin: origin, size: size), display: true)
    self.panel = panel
    panel.orderFrontRegardless()
    if preferences.thumbnails && CGPreflightScreenCaptureAccess() {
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

  private func loadImages(pid: pid_t) async {
    guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
      !Task.isCancelled else { return }
    let candidates = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
    for row in windows {
      let byTitle = candidates.filter { !row.title.isEmpty && $0.title == row.title }
      let byFrame = (byTitle.isEmpty ? candidates : byTitle).filter { $0.frame == row.frame }
      guard let match = byTitle.count == 1 ? byTitle.first : (byFrame.count == 1 ? byFrame.first : nil)
      else { continue }
      let image: CGImage?
      if #available(macOS 14, *) {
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
      windows[index].image = image
    }
  }

  fileprivate func select(_ row: PreviewWindow) {
    guard let app = target else { return }
    hide()
    if attribute(row.element, kAXMinimizedAttribute) as? Bool == true {
      AXUIElementSetAttributeValue(row.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }
    app.unhide()
    app.activate(options: [.activateIgnoringOtherApps])
    AXUIElementPerformAction(row.element, kAXRaiseAction as CFString)
  }

  public func page(command: String?) -> AnyView { AnyView(PreviewSettings(plugin: self)) }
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
              Text(row.title.isEmpty ? (app.localizedName ?? "窗口") : row.title)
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
