import AppKit

struct ClipboardPayload {
  let kind: String
  let data: Data
  var text: String = ""

  static let byteLimit = 32 * 1024 * 1024

  private struct Representation: Codable {
    let type: String
    let data: Data
  }

  private static let formatted: Set<NSPasteboard.PasteboardType> = [
    .html, .rtf, .rtfd, .init("com.apple.webarchive"), .init("Apple Web Archive pasteboard type"),
  ]
  private static let images: Set<NSPasteboard.PasteboardType> = [
    .png, .tiff, .init("public.jpeg"), .init("com.compuserve.gif"), .init("public.heic"),
    .init("org.webmproject.webp"),
  ]
  private static let supported = formatted.union(images).union([.string])
  private static let excluded: Set<NSPasteboard.PasteboardType> = [
    .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType"),
  ]

  @MainActor static func capture(_ board: NSPasteboard) throws -> Self? {
    let items = board.pasteboardItems ?? []
    guard !items.contains(where: { !excluded.isDisjoint(with: $0.types) }) else { return nil }
    let readable = items.filter { !supported.isDisjoint(with: $0.types) }
    guard let first = readable.first else { return nil }

    if readable.count == 1, formatted.isDisjoint(with: first.types) {
      if images.isDisjoint(with: first.types) {
        guard let string = first.string(forType: .string), !string.isEmpty else { return nil }
        return Self(kind: "text", data: Data(string.utf8))
      }
      if !first.types.contains(.string) {
        if let png = first.data(forType: .png) { return Self(kind: "image", data: png) }
        if let tiff = first.data(forType: .tiff), let bitmap = NSBitmapImageRep(data: tiff),
          let png = bitmap.representation(using: .png, properties: [:])
        { return Self(kind: "image", data: png) }
      }
    }

    // Each item can advertise several equivalent formats. Preserve their order and grouping.
    var archived: [[Representation]] = []
    var strings: [String] = []
    var size = 0
    for item in readable {
      var representations: [Representation] = []
      for type in item.types where supported.contains(type) {
        guard let bytes = item.data(forType: type), !bytes.isEmpty else { continue }
        guard bytes.count <= byteLimit - size else { throw StorageError("单条记录超过 32 MB") }
        size += bytes.count
        representations.append(.init(type: type.rawValue, data: bytes))
      }
      guard !representations.isEmpty else { continue }
      archived.append(representations)
      if let text = item.string(forType: .string), !text.isEmpty {
        strings.append(text)
      } else if let rtfd = representations.first(where: { $0.type == NSPasteboard.PasteboardType.rtfd.rawValue }),
        let text = NSAttributedString(rtfd: rtfd.data, documentAttributes: nil)?.string {
        strings.append(text)
      } else if let rtf = representations.first(where: { $0.type == NSPasteboard.PasteboardType.rtf.rawValue }),
        let text = NSAttributedString(rtf: rtf.data, documentAttributes: nil)?.string {
        strings.append(text)
      }
    }
    guard !archived.isEmpty else { return nil }
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    return try Self(kind: "rich", data: encoder.encode(archived), text: strings.joined(separator: "\n"))
  }

  @MainActor func write(to board: NSPasteboard) throws -> Bool {
    if kind == "rich" {
      let archived = try PropertyListDecoder().decode([[Representation]].self, from: data)
      var items: [NSPasteboardItem] = []
      for representations in archived {
        let item = NSPasteboardItem()
        for representation in representations {
          let type = NSPasteboard.PasteboardType(representation.type)
          guard Self.supported.contains(type), item.setData(representation.data, forType: type)
          else { return false }
        }
        guard !item.types.isEmpty else { return false }
        items.append(item)
      }
      guard !items.isEmpty else { return false }
      board.clearContents()
      return board.writeObjects(items)
    }
    guard kind == "image" || kind == "text" else { return false }
    board.clearContents()
    if kind == "image" { return board.setData(data, forType: .png) }
    return board.setString(String(decoding: data, as: UTF8.self), forType: .string)
  }
}
