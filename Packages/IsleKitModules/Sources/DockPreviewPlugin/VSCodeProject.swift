import AppKit

enum VSCodeProject {
  private struct Storage: Decodable {
    let windowsState: State

    struct State: Decodable {
      let openedWindows: [Window]
    }

    struct Window: Decodable {
      let folder: String?
      let workspaceIdentifier: Workspace?
      let remoteAuthority: String?
    }

    struct Workspace: Decodable {
      let configURIPath: String
    }
  }

  static func project(for title: String, liveTitles: [String], storage: Data) -> URL? {
    guard let state = try? JSONDecoder().decode(Storage.self, from: storage).windowsState else { return nil }
    let projects = state.openedWindows.compactMap { window -> URL? in
      guard window.remoteAuthority?.isEmpty != false,
        let uri = window.folder ?? window.workspaceIdentifier?.configURIPath,
        let url = URL(string: uri), url.isFileURL, (url.host ?? "").isEmpty,
        url.path.hasPrefix("/") else { return nil }
      return url.standardizedFileURL
    }
    // Saved state can lag behind a renamed or closed window. Only use a complete,
    // one-to-one match to the live project windows.
    guard projects.count == liveTitles.count, Set(projects).count == projects.count else { return nil }
    func match(_ windowTitle: String) -> URL? {
      let parts = windowTitle.components(separatedBy: " — ")
      var root = parts.last ?? ""
      if root == "Visual Studio Code", parts.count > 1 { root = parts[parts.count - 2] }
      if root.hasPrefix("● ") { root.removeFirst(2) }
      let matches = projects.filter { url in
        if url.pathExtension == "code-workspace" {
          let name = url.deletingPathExtension().lastPathComponent
          return root == name || root == name + " (Workspace)" || root == url.lastPathComponent
        }
        return root == url.lastPathComponent
      }
      return matches.count == 1 ? matches.first : nil
    }
    guard liveTitles.contains(title), Set(liveTitles.compactMap(match)).count == liveTitles.count else { return nil }
    return match(title)
  }

  @MainActor static func focus(title: String, liveTitles: [String], app: NSRunningApplication) -> Bool {
    guard app.bundleIdentifier == "com.microsoft.VSCode", let bundle = app.bundleURL,
      NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.VSCode")
        .filter({ $0.activationPolicy == .regular && !$0.isTerminated }).map(\.processIdentifier) == [app.processIdentifier],
      let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
      let data = try? Data(contentsOf: support.appendingPathComponent("Code/User/globalStorage/storage.json")),
      let url = project(for: title, liveTitles: liveTitles, storage: data) else { return false }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue || url.pathExtension == "code-workspace" else { return false }
    let request = Process()
    request.executableURL = bundle.appendingPathComponent("Contents/Resources/app/bin/code")
    request.arguments = [url.path]
    request.standardOutput = FileHandle.nullDevice
    request.standardError = FileHandle.nullDevice
    var environment = ProcessInfo.processInfo.environment
    environment.removeValue(forKey: "VSCODE_IPC_HOOK_CLI")
    request.environment = environment
    do {
      try request.run()
      return true
    } catch {
      return false
    }
  }
}
