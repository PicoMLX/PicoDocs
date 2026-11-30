import Foundation

/// Finds independently owned text runs and locates their original XML bytes.
struct PowerPointSlideText {
    typealias Element = OOXMLSourceXML.Element
    typealias EditError = PowerPointTextEditor.EditError

    struct Target {
        let run: PowerPointTextRun
        let element: Element
    }

    private struct Shape {
        var id: UInt32?
        var name = ""
        var propertyCount = 0
        var bodyCount = 0
        var paragraph = 0
        var runNumber = 0
        var unsupported = false
        var localRuns: [(paragraph: Int, number: Int, element: Element)] = []
    }

    private struct Run {
        var text: Element?
        var properties = 0
        var unsupported = false
    }

    let bytes: [UInt8]
    let targets: [Target]

    init(_ data: Data, slideID: UInt32, slideNumber: Int, blocked: [UInt32: Set<Int>]) throws {
        let bytes = Array(data)
        self.bytes = bytes
        var presentationNamespace: String?
        var drawingNamespace: String?
        var commonSlides = 0, shapeTrees = 0
        var shape: Shape?
        var run: Run?
        var shapeIDs = Set<UInt32>(), duplicates = Set<UInt32>()
        var result: [Target] = []
        var remaining = 32 * 1024 * 1024
        try OOXMLSourceXML.scan(data, unsupported: EditError.unsupportedPresentation) { element, ancestors, closing in
            let depth = ancestors.count
            if depth == 0, !closing {
                guard element.name == "sld" else { throw EditError.unsupportedPresentation }
                switch element.namespace {
                case "http://schemas.openxmlformats.org/presentationml/2006/main":
                    drawingNamespace = "http://schemas.openxmlformats.org/drawingml/2006/main"
                case "http://purl.oclc.org/ooxml/presentationml/main":
                    drawingNamespace = "http://purl.oclc.org/ooxml/drawingml/main"
                default:
                    throw EditError.unsupportedPresentation
                }
                presentationNamespace = element.namespace
            }
            let native = element.namespace == presentationNamespace
            let drawing = element.namespace == drawingNamespace
            if !closing, native {
                if depth == 1, element.name == "cSld" { commonSlides += 1 }
                if depth == 2, ancestors[1].name == "cSld", ancestors[1].namespace == presentationNamespace,
                   element.name == "spTree" { shapeTrees += 1 }
            }
            guard depth >= 3, ancestors[1].name == "cSld", ancestors[2].name == "spTree",
                  ancestors[1].namespace == presentationNamespace, ancestors[2].namespace == presentationNamespace else { return }

            if native, !closing, element.name == "cNvPr",
               let id = element.attributes["id"].flatMap(UInt32.init), !shapeIDs.insert(id).inserted {
                duplicates.insert(id)
            }
            if depth == 3, native, element.name == "sp" {
                if closing {
                    if let complete = shape, !complete.unsupported, complete.propertyCount == 1, complete.bodyCount == 1,
                       let id = complete.id {
                        for local in complete.localRuns where blocked[id]?.contains(local.paragraph) != true {
                            let snapshot = PowerPointTextRun(
                                slideID: slideID, slideNumber: slideNumber, shapeID: id, shapeName: complete.name,
                                paragraphNumber: local.paragraph, runNumber: local.number, text: local.element.text
                            )
                            result.append(Target(run: snapshot, element: local.element))
                        }
                    }
                    shape = nil
                } else {
                    shape = Shape()
                }
                return
            }
            guard shape != nil else { return }
            if !closing, native {
                if depth == 4, element.name == "nvSpPr" { shape?.propertyCount += 1 }
                if depth == 4, element.name == "txBody" { shape?.bodyCount += 1 }
                if depth == 5, ancestors[4].namespace == presentationNamespace, ancestors[4].name == "nvSpPr",
                   element.name == "cNvPr" {
                    guard shape?.id == nil, let id = element.attributes["id"].flatMap(UInt32.init), id > 0 else {
                        shape?.unsupported = true
                        return
                    }
                    shape?.id = id
                    shape?.name = element.attributes["name"] ?? ""
                    if ["1", "true"].contains(element.attributes["hidden"] ?? "") { shape?.unsupported = true }
                }
                if depth == 6, ancestors[4].name == "nvSpPr", ancestors[5].name == "nvPr", element.name == "ph",
                   ["dt", "ftr", "hdr", "sldNum"].contains(element.attributes["type"] ?? "") {
                    shape?.unsupported = true
                }
            }
            if !closing, drawing, depth >= 6, ancestors[4].name == "nvSpPr",
               (element.name == "spLocks" && ["1", "true"].contains(element.attributes["noTextEdit"] ?? "")
                || ["hlinkClick", "hlinkMouseOver"].contains(element.name)) {
                shape?.unsupported = true
            }

            guard depth >= 5, ancestors[4].namespace == presentationNamespace, ancestors[4].name == "txBody" else { return }
            if depth == 5, drawing, element.name == "p", !closing {
                shape?.paragraph += 1
                shape?.runNumber = 0
            }
            guard depth >= 6, ancestors[5].namespace == drawingNamespace, ancestors[5].name == "p" else { return }
            if depth == 6, drawing, element.name == "r" {
                if closing {
                    if let complete = run, !complete.unsupported, complete.properties <= 1,
                       let text = complete.text, let paragraph = shape?.paragraph, let number = shape?.runNumber {
                        let cost = (shape?.name.utf8.count ?? 0) + text.text.utf8.count + 128
                        guard cost <= remaining else { throw PicoDocsError.parsingError }
                        remaining -= cost
                        shape?.localRuns.append((paragraph, number, text))
                    }
                    run = nil
                } else {
                    shape?.runNumber += 1
                    run = Run()
                }
                return
            }
            guard run != nil, closing else { return }
            if depth == 7 {
                if drawing, element.name == "t", run?.text == nil, !element.selfClosing,
                   element.text.utf16.count <= 32_767, !bytes[element.body].contains(60) {
                    run?.text = element
                } else if drawing, element.name == "rPr" {
                    run?.properties += 1
                } else {
                    run?.unsupported = true
                }
            } else if drawing, ["hlinkClick", "hlinkMouseOver"].contains(element.name) {
                run?.unsupported = true
            }
        }
        guard commonSlides == 1, shapeTrees == 1 else { throw EditError.unsupportedPresentation }
        targets = result.filter { !duplicates.contains($0.run.shapeID) }
    }
}
