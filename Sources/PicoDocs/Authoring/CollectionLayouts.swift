import Foundation

extension Authoring.Canvas {
  /// All text remains independent of rules, panels and photos, including on
  /// export to formats where a grouped object would turn into a bitmap.
  mutating func collectionLayout(
    _ layout: Authoring.Slide.Layout, entries: [Authoring.Slide.Entry],
    media: [String: Authoring.Media]
  ) throws {
    typealias Failure = Authoring.Failure
    typealias Frame = Authoring.Frame
    let maximum = layout == .gallery ? 3 : layout == .metrics ? 4 : 5
    guard (2...maximum).contains(entries.count) else {
      throw Failure.invalid("Supply 2–\(maximum) entries for \(layout.rawValue)")
    }
    let count = Double(entries.count)
    let gap = 22.0
    let column = (852 - (count - 1) * gap) / count
    let t = theme
    if layout == .timeline { try box(Frame(54, 232, 852, 2), fill: t.ink) }
    for (i, entry) in entries.enumerated() {
      guard !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        (layout == .gallery) == (entry.image != nil), entry.fit == nil || layout == .gallery,
        entry.value == nil || layout == .metrics || layout == .timeline
      else {
        throw Failure.invalid("Check title, value and image on \(layout.rawValue) entry \(i+1)")
      }
      let x = 54 + Double(i) * (column + gap)
      let detail = entry.detail ?? ""
      let ordinal = "0\(i+1)"
      switch layout {
      case .agenda:
        let step = 344 / count
        let y = 151 + step * Double(i)
        try box(Frame(54, y, 852, 1.5), fill: t.tint)
        try box(Frame(54, y + 12, 58, step - 20), ordinal, 22, t.accent, bold: true)
        try box(
          Frame(124, y + 12, detail.isEmpty ? 782 : 313, step - 20),
          entry.title, 24, t.ink, bold: true)
        try box(Frame(462, y + 13, 444, step - 21), detail, 17, t.ink)
      case .metrics:
        guard let number = entry.value,
          !number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw Failure.invalid("Supply a display value for every metric") }
        try box(Frame(x, 158, column, 5), fill: i == 0 ? t.accent : t.ink)
        try box(Frame(x, 190, column, 103), number, 58, i == 0 ? t.accent : t.ink, bold: true)
        try box(Frame(x, 305, column, 65), entry.title, 23, t.ink, bold: true)
        try box(Frame(x, 371, column, 116), detail, 17, t.ink)
      case .timeline:
        try box(Frame(x, 162, column, 59), entry.value ?? ordinal, 20, t.accent, bold: true)
        try box(Frame(x, 225, 16, 16), fill: t.accent)
        try box(Frame(x, 264, column, 62), entry.title, 23, t.ink, bold: true)
        try box(Frame(x, 332, column, 153), detail, 17, t.ink)
      case .gallery:
        guard let key = entry.image, let asset = media[key] else {
          throw Failure.invalid("Supply a local image for gallery entry \(i+1)")
        }
        let f = Frame(x, 151, column, 211)
        // Avoid cropping away most of a portrait or panorama.
        let scale = asset.ratio * f.height / f.width
        let fit = entry.fit ?? (min(scale, 1 / scale) >= 0.6 ? .cover : .contain)
        if fit == .contain { try box(f, fill: t.tint) }
        let placement = try Authoring.Placement(.init(key, fit: fit), asset, defaultFrame: f)
        items.append(.picture(asset, placement))
        try box(Frame(x, 381, column, 49), entry.title, 21, t.ink, bold: true)
        try box(Frame(x, 435, column, 58), detail, 16, t.ink)
      default: throw Failure.invalid("Choose a collection layout")
      }
    }
  }
}
