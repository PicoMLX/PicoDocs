//
//  ReadabilityScorer.swift
//  PicoDocs
//
//  A pure-Swift, dependency-free port of the core of Mozilla's Readability
//  `grabArticle` scoring, run over a SwiftSoup DOM. This replaces the deleted
//  WKWebView + bundled Readability.js path: it needs no JavaScript engine and no
//  main-thread hop, so it runs off-actor like the rest of the engine.
//
//  It is intentionally a *subset* of Readability.js — strip unlikely nodes,
//  score paragraphs by text/comma/class signals, propagate to ancestors, pick a
//  top candidate, then pull in qualifying siblings. When it can't find a
//  confident article it returns `nil`, and `HTMLConverter` falls back to
//  converting the whole document body (i.e. no regression versus skipping it).
//

import Foundation
import SwiftSoup

enum ReadabilityScorer {

    /// The extracted article: the DOM subtree to render (kept attached to its
    /// owner document so relative links still resolve) plus a `Readable` value
    /// carrying the title/byline/excerpt/site metadata.
    struct Result {
        let article: Element
        let readable: Readable
    }

    /// Minimum extracted text length to trust the result. Below this we return
    /// `nil` so the caller converts the full body instead of a tiny fragment.
    private static let minArticleTextLength = 140
    private static let retryBelowTextLength = 500

    private struct Heuristics: OptionSet {
        let rawValue: Int

        static let filterUnlikelyNodes = Self(rawValue: 1 << 0)
        static let classWeights = Self(rawValue: 1 << 1)
        static let filterShortSiblings = Self(rawValue: 1 << 2)
        static let filterExplicitBoilerplate = Self(rawValue: 1 << 3)
    }

    private static let initialHeuristics: Heuristics = [.filterUnlikelyNodes, .classWeights, .filterShortSiblings]
    // Retries relax broad pruning while continuing to remove explicit
    // discussion containers and site footers.
    private static let retries: [Heuristics] = [
        [.filterExplicitBoilerplate, .classWeights, .filterShortSiblings],
        [.filterExplicitBoilerplate, .filterShortSiblings],
        [.filterExplicitBoilerplate],
    ]

    /// Each attempt reparses the original document because stripping and
    /// sibling selection both mutate the DOM.
    static func parse(_ html: String, baseURI: String) -> Result? {
        // Keep the full-body fallback for pages without a credible initial
        // candidate. Retries correct short, confidently selected fragments.
        guard !Task.isCancelled, let document = try? SwiftSoup.parse(html, baseURI),
              let first = parseAttempt(document, heuristics: initialHeuristics) else { return nil }
        guard first.readable.length < retryBelowTextLength else { return first }

        let selected = selectedArticle(in: first.article)
        let retainedBlocks = selected.map(narrativeBlocks) ?? []
        let retainedMedia: [MediaReference]
        if let selected {
            // A source we cannot identify or compare should not be lost to a retry.
            guard let references = mediaReferences(in: selected) else { return first }
            retainedMedia = references
        } else {
            retainedMedia = []
        }
        var best = first
        for heuristics in retries {
            guard !Task.isCancelled, let document = try? SwiftSoup.parse(html, baseURI) else { break }
            guard let result = parseAttempt(document, heuristics: heuristics) else { continue }
            // Recovered blocks can appear between the original paragraphs.
            guard retains(retainedBlocks, in: result.readable.textContent),
                  retainsMedia(retainedMedia, in: result.article) else { continue }
            if result.readable.length >= retryBelowTextLength { return result }
            if result.readable.length > best.readable.length { best = result }
        }
        return best
    }

    private static func isSemanticArticle(_ element: Element) -> Bool {
        element.tagName().lowercased() == "article" || attr(element, "role").lowercased() == "article"
    }

    private static func isDeclaredArticleBody(_ element: Element) -> Bool {
        attr(element, "itemprop").split(whereSeparator: \.isWhitespace).contains("articleBody")
    }

    private static func selectedArticle(in root: Element) -> Element? {
        var ancestor: Element? = root
        var insideNamedArticle = false
        while let element = ancestor {
            if isSemanticArticle(element) { return root }
            insideNamedArticle = insideNamedArticle || isNamedArticle(element)
            ancestor = element.parent()
        }
        // Sibling assembly can return a wrapper around the selected article.
        if let semantic = (try? root.select("article, [role=article]"))?.array()
            .first(where: { text($0).count >= minArticleTextLength }) {
            return semantic
        }
        if insideNamedArticle { return root }
        return (try? root.select("div[class], div[id], section[class], section[id]"))?.array().first {
            isNamedArticle($0) && text($0).count >= minArticleTextLength
        }
    }

    // More specific than the scorer's general positive signals: names like
    // "content" and "page" also occur on site-wide and fallback wrappers.
    private static let articleNameTokens: Set<Substring> = ["article", "entry", "hentry", "post", "story"]

    private static func isNamedArticle(_ element: Element) -> Bool {
        let tag = element.tagName().lowercased()
        guard tag == "div" || tag == "section" else { return false }
        let signature = (attr(element, "class") + " " + attr(element, "id")).lowercased()
        guard !negative.contains(where: { signature.contains($0) }) else { return false }
        return signature.split { !$0.isLetter && !$0.isNumber }.contains(where: articleNameTokens.contains)
    }

    /// Collect disjoint text runs at DOM block boundaries, keeping inline
    /// phrases and visible text in mixed-content containers together.
    private static func narrativeBlocks(in root: Element) -> [String] {
        var pending: [(Node, Bool)] = [(root, false)]
        var blocks: [String] = []
        var inlineText = ""
        func flush() {
            let block = StringUtil.normaliseWhitespace(inlineText).trimmingCharacters(in: .whitespacesAndNewlines)
            if !block.isEmpty { blocks.append(block) }
            inlineText = ""
        }
        while let (node, exiting) = pending.popLast() {
            if exiting {
                flush()
            } else if let text = node as? TextNode {
                inlineText += text.getWholeText()
            } else if let element = node as? Element {
                if element.isBlock() {
                    flush()
                    pending.append((element, true))
                } else if element.tagName().lowercased() == "br" {
                    inlineText.append(" ")
                }
                pending.append(contentsOf: element.getChildNodes().reversed().map { ($0, false) })
            }
        }
        flush()
        return blocks
    }

    private static func retains(_ blocks: [String], in candidate: String) -> Bool {
        guard !blocks.isEmpty else { return true }
        let normalized = StringUtil.normaliseWhitespace(candidate)
        var start = normalized.startIndex
        for block in blocks {
            guard let match = normalized.range(of: block, options: .literal, range: start..<normalized.endIndex) else {
                return false
            }
            start = match.upperBound
        }
        return true
    }

    private struct MediaReference: Equatable {
        let kind: String
        let source: String
    }

    /// Capture media in document order, with a cap on references and URL bytes.
    private static func mediaReferences(in root: Element) -> [MediaReference]? {
        var pending = [root]
        var references: [MediaReference] = []
        var remainingBytes = 64 * 1024
        while let element = pending.popLast() {
            let kind = element.tagName().lowercased()
            let children = element.children().array()
            pending.append(contentsOf: children.reversed())
            let source: String
            switch kind {
            case "img":
                source = HTMLToMarkdown.imageSource(element)
            case "picture":
                guard children.contains(where: { $0.tagName().lowercased() == "img" }) else { return nil }
                continue
            case "video", "audio":
                source = attr(element, "src").trimmingCharacters(in: .whitespacesAndNewlines)
                if source.isEmpty {
                    guard children.contains(where: { $0.tagName().lowercased() == "source" }) else { return nil }
                    continue
                }
            case "source":
                switch element.parent()?.tagName().lowercased() {
                case "picture":
                    source = HTMLToMarkdown.imageSource(element)
                case "video", "audio":
                    source = attr(element, "src").trimmingCharacters(in: .whitespacesAndNewlines)
                default:
                    continue
                }
            default:
                continue
            }
            guard !source.isEmpty, references.count < 128, source.utf8.count <= remainingBytes else { return nil }
            let resolved = HTMLToMarkdown.resolvedMediaSource(source, in: element)
            guard resolved.utf8.count <= remainingBytes else { return nil }
            remainingBytes -= resolved.utf8.count
            references.append(MediaReference(kind: kind, source: resolved))
        }
        return references
    }

    private static func retainsMedia(_ initial: [MediaReference], in candidate: Element) -> Bool {
        guard !initial.isEmpty else { return true }
        guard let references = mediaReferences(in: candidate) else { return false }
        var next = 0
        for reference in references where reference == initial[next] {
            next += 1
            if next == initial.count { return true }
        }
        return false
    }

    private static func parseAttempt(_ document: Document, heuristics: Heuristics) -> Result? {
        guard let body = document.body() else { return nil }

        let meta = metadata(document)
        stripUnlikelyNodes(in: body, heuristics: heuristics)

        // Score the candidate paragraphs and propagate to their ancestors.
        var scores: [ObjectIdentifier: Double] = [:]
        var candidates: [Element] = []

        for paragraph in scoreableNodes(in: body) {
            let innerText = text(paragraph)
            guard innerText.count >= 25 else { continue }

            let ancestors = ancestorChain(paragraph, max: 3)
            guard !ancestors.isEmpty else { continue }

            var contentScore = 1.0
            contentScore += Double(innerText.filter { $0 == "," }.count)
            contentScore += Double(min(innerText.count / 100, 3))

            for (level, ancestor) in ancestors.enumerated() {
                let key = ObjectIdentifier(ancestor)
                if scores[key] == nil {
                    let weight = heuristics.contains(.classWeights) ? classWeight(ancestor) : 0
                    scores[key] = baseScore(ancestor) + weight
                    candidates.append(ancestor)
                }
                let divider: Double = level == 0 ? 1 : (level == 1 ? 2 : Double(level) * 3)
                scores[key, default: 0] += contentScore / divider
            }
        }

        // Scale each candidate by (1 - link density) and pick the best.
        // Discovery order breaks ties consistently across fresh parses.
        var bestCandidate: Element?
        var topScore = -Double.greatestFiniteMagnitude
        for element in candidates {
            let key = ObjectIdentifier(element)
            let scaled = (scores[key] ?? 0) * (1 - linkDensity(element))
            scores[key] = scaled
            if scaled > topScore {
                topScore = scaled
                bestCandidate = element
            }
        }
        guard let topCandidate = bestCandidate else { return nil }

        let article = editorialCollection(containing: topCandidate) ?? assembleArticle(
            topCandidate, topScore: topScore, scores: scores,
            minSiblingTextLength: heuristics.contains(.filterShortSiblings) ? 25 : 1
        )

        let articleText = text(article)
        guard articleText.count >= minArticleTextLength else { return nil }

        let html = (try? article.outerHtml()) ?? ""
        let readable = Readable(
            title: meta.title ?? "",
            content: html,
            textContent: articleText,
            length: articleText.count,
            excerpt: meta.excerpt,
            byline: meta.byline,
            dir: nil,
            siteName: meta.siteName,
            lang: meta.lang
        )
        return Result(article: article, readable: readable)
    }

    // MARK: - Stripping

    /// Tags that are never article content.
    private static let stripTags: Set<String> = [
        "script", "style", "noscript", "nav", "aside", "form",
        "button", "input", "select", "textarea", "iframe", "svg", "object", "embed",
    ]

    /// class/id/role substrings that mark a node as unlikely to be content.
    private static let unlikely: [String] = [
        "-ad-", "ai2html", "banner", "breadcrumb", "combx", "comment", "community",
        "cover-wrap", "disqus", "extra", "footer", "gdpr", "header", "legends", "menu",
        "menubar", "related", "remark", "replies", "rss", "shoutbox", "sidebar",
        "skyscraper", "social", "sponsor", "supplemental", "ad-break", "agegate",
        "pagination", "pager", "popup", "yom-remote", "nav", "masthead", "modal",
        "cookie", "complementary", "contentinfo", "dialog", "share",
        "newsletter", "promo", "subscribe", "signup", "sign-up", "paywall",
    ]

    /// Substrings that keep a node even if it also matched `unlikely`. Includes
    /// the positive article signals (`post`/`entry`/`hentry`) so common article
    /// header/lead wrappers like `entry-header` or `post-header` survive (they
    /// match `unlikely` via "header" but carry the visible title/byline/lead).
    private static let maybe: [String] = [
        "and", "article", "body", "column", "content", "main", "shadow",
        "post", "entry", "hentry", "h-entry",
    ]
    private static let equationTags: Set<String> = ["math", "mjx-container"]

    // Exact class and ID tokens avoid discarding editorial commentary.
    private static let commentContainerNames: Set<Substring> = [
        "comment", "comments", "comment-list", "comments-list", "comment-thread", "comments-thread",
        "comment-section", "comments-section", "disqus_thread",
    ]

    private static func isCommentContainer(_ element: Element) -> Bool {
        let names = (attr(element, "class") + " " + attr(element, "id")).lowercased()
        return names.split(whereSeparator: \.isWhitespace).contains(where: commentContainerNames.contains)
    }

    /// Recursively removes never-content tags and unlikely-candidate nodes,
    /// pruning whole subtrees in place. We never recurse into a node we remove,
    /// so discarded subtrees aren't processed (cheaper than flattening the whole
    /// tree first, then revisiting children of already-removed ancestors).
    private static func stripUnlikelyNodes(in element: Element, heuristics: Heuristics, insideArticle: Bool = false) {
        let articleContext = insideArticle || isSemanticArticle(element)
        for child in element.children().array() {
            let tag = child.tagName().lowercased()
            // Never strip anchors themselves, but still descend into kept nodes.
            if tag != "a" {
                let siteFooter = !articleContext && (tag == "footer" || attr(child, "role").lowercased() == "contentinfo")
                if stripTags.contains(tag)
                    || (heuristics.contains(.filterExplicitBoilerplate) && (siteFooter || isCommentContainer(child))) {
                    try? child.remove()
                    continue
                }
                // MathJax adds CtxtMenu classes to the equation itself.
                // A widget may use an article's entire body as its mount point.
                // Keep the explicitly declared body while still pruning its children.
                if heuristics.contains(.filterUnlikelyNodes), !equationTags.contains(tag) {
                    let signature = (attr(child, "class") + " " + attr(child, "id") + " " + attr(child, "role"))
                        .lowercased()
                    if !signature.isEmpty,
                       unlikely.contains(where: { signature.contains($0) }),
                       !maybe.contains(where: { signature.contains($0) }),
                       !isDeclaredArticleBody(child) {
                        try? child.remove()
                        continue
                    }
                }
            }
            stripUnlikelyNodes(in: child, heuristics: heuristics, insideArticle: articleContext)
        }
    }

    // MARK: - Candidate collection & scoring

    /// Block-level tags whose presence means a `<div>` is a wrapper, not a leaf
    /// paragraph.
    private static let blockTags: Set<String> = [
        "div", "p", "section", "article", "ul", "ol", "dl", "table", "pre",
        "blockquote", "figure", "header", "footer", "aside", "nav",
        "h1", "h2", "h3", "h4", "h5", "h6",
    ]

    /// Nodes whose text contributes to scoring: paragraphs, table cells, preformatted
    /// blocks, and "leaf" divs (divs with no block-level children, i.e. text wrappers).
    private static func scoreableNodes(in body: Element) -> [Element] {
        descendants(of: body).filter { element in
            switch element.tagName().lowercased() {
            case "p", "td", "pre":
                return true
            case "div":
                return !element.children().array().contains { blockTags.contains($0.tagName().lowercased()) }
            default:
                return false
            }
        }
    }

    /// Per-tag starting score (mirrors Readability's `initializeNode`).
    private static func baseScore(_ element: Element) -> Double {
        var score: Double
        switch element.tagName().lowercased() {
        case "div":
            score = 5
        case "pre", "td", "blockquote":
            score = 3
        case "address", "ol", "ul", "dl", "dd", "dt", "li", "form":
            score = -3
        case "h1", "h2", "h3", "h4", "h5", "h6", "th":
            score = -5
        default:
            score = 0
        }
        return score
    }

    /// +/- weight from positive/negative class & id signals.
    private static func classWeight(_ element: Element) -> Double {
        let signature = (attr(element, "class") + " " + attr(element, "id")).lowercased()
        var weight = 0.0
        if negative.contains(where: { signature.contains($0) }) { weight -= 25 }
        if positive.contains(where: { signature.contains($0) }) { weight += 25 }
        return weight
    }

    private static let positive: [String] = [
        "article", "body", "content", "entry", "hentry", "h-entry", "main", "page",
        "pagination", "post", "text", "blog", "story", "column",
    ]

    private static let negative: [String] = [
        "hidden", "banner", "combx", "comment", "com-", "contact", "foot", "footer",
        "footnote", "gdpr", "masthead", "media", "meta", "outbrain", "promo", "related",
        "scroll", "share", "shoutbox", "sidebar", "skyscraper", "sponsor", "shopping",
        "tags", "widget", "social", "modal", "popup",
    ]

    /// Ratio of link text to total text — high means navigation/boilerplate.
    private static func linkDensity(_ element: Element) -> Double {
        let total = Double(text(element).count)
        guard total > 0 else { return 0 }
        var linkLength = 0
        for anchor in (try? element.getElementsByTag("a").array()) ?? [] {
            linkLength += text(anchor).count
        }
        return Double(linkLength) / total
    }

    // MARK: - Sibling aggregation

    /// A short article preview in a multi-section index belongs with its
    /// topical peers. Keep the collection within the main landmark instead
    /// of broadening a retry to the page wrapper and unrelated feeds.
    private static func editorialCollection(containing candidate: Element) -> Element? {
        let trail = [candidate] + ancestorChain(candidate, max: 16)
        guard let cardIndex = trail.firstIndex(where: isSemanticArticle),
              let item = trail[cardIndex].parent(), item.tagName() == "li",
              let list = item.parent(), list.tagName() == "ul" || list.tagName() == "ol",
              text(candidate).count < retryBelowTextLength else { return nil }

        let containers = trail.dropFirst(cardIndex + 1)
        guard !containers.contains(where: { isSemanticArticle($0) || isDeclaredArticleBody($0) }),
              let section = containers.first(where: { $0.tagName() == "section" }),
              let group = section.parent(),
              let groupIndex = trail.firstIndex(where: { $0 === group }),
              trail.dropFirst(groupIndex + 1).contains(where: { $0.tagName() == "main" || attr($0, "role") == "main" }) else {
            return nil
        }

        let sections = group.children().array().filter { child in
            child.tagName() == "section" && ((try? child.select("ul > li > article, ol > li > article").size()) ?? 0) >= 2
        }
        guard sections.count >= 2, sections.contains(where: { $0 === section }) else { return nil }
        for child in group.children().array() where isSkippableAdSlot(child) {
            try? child.remove()
        }
        return group
    }

    /// An empty ad mount, its skip link, and the local target after the mount
    /// identify an interstitial even when its wrapper has no meaningful class.
    private static func isSkippableAdSlot(_ element: Element) -> Bool {
        guard element.tagName() == "div" else { return false }
        let children = element.children().array()
        guard let mount = children.firstIndex(where: { $0.hasClass("ad") && text($0).isEmpty }) else {
            return false
        }
        let targets = Set(children.dropFirst(mount + 1).compactMap { child -> String? in
            let id = attr(child, "id")
            return !id.isEmpty && text(child).isEmpty ? "#" + id : nil
        })
        let hasSkipLink = children.prefix(upTo: mount).contains {
            $0.tagName() == "a" && targets.contains(attr($0, "href"))
        }
        return hasSkipLink && text(element).count < minArticleTextLength && !hasMediaOrMath(element)
    }

    /// Table-structure tags whose Markdown only renders correctly from the
    /// enclosing `<table>` (HTMLToMarkdown only has a `table` handler).
    private static let tableSectionTags: Set<String> = [
        "td", "th", "tr", "tbody", "thead", "tfoot", "caption", "col", "colgroup",
    ]

    /// Assembles the final article subtree. Readability merges the top candidate
    /// with its qualifying siblings; to preserve reading order we keep them in
    /// place and prune the rest. Because nothing is moved, original DOM order and
    /// per-node base URIs (link resolution) are preserved — the same ordered set
    /// as Readability's "wrap siblings in a new container", without allocating a
    /// node or relying on element-construction APIs.
    private static func assembleArticle(
        _ topCandidate: Element, topScore: Double, scores: [ObjectIdentifier: Double], minSiblingTextLength: Int
    ) -> Element {
        // A candidate inside a table renders correctly only from the <table>
        // (otherwise the cells are concatenated instead of forming a table).
        let candidate = enclosingTable(of: topCandidate) ?? topCandidate

        // Choose the root to filter and the child to always keep (the anchor):
        //  - a normal candidate: filter its parent's children, keep the candidate;
        //  - a body-level candidate (flat layout where <body> itself wins): filter
        //    <body>'s own children so promo/newsletter blocks don't leak.
        let root: Element
        let anchor: Element?
        if candidate.tagName().lowercased() == "body" || candidate.parent() == nil {
            root = candidate
            anchor = nil
        } else if let parent = candidate.parent() {
            root = parent
            anchor = candidate
        } else {
            return candidate
        }

        let expanded = isSemanticArticle(candidate) ? nil : expandedArticleScope(from: root)
        let threshold = max(10.0, topScore * 0.2)
        pruneArticleSiblings(in: root, anchor: anchor, threshold: threshold, scores: scores,
                             minTextLength: minSiblingTextLength, expanding: false)
        guard let expanded else { return root }
        var branch = root
        while branch !== expanded.root, let parent = branch.parent() {
            pruneArticleSiblings(in: parent, anchor: branch, threshold: threshold, scores: scores,
                                 minTextLength: minSiblingTextLength, expanding: true,
                                 matchingPeers: parent === expanded.root ? expanded.matchingPeers : nil)
            branch = parent
        }
        return branch
    }

    private static func pruneArticleSiblings(
        in root: Element, anchor: Element?, threshold: Double, scores: [ObjectIdentifier: Double],
        minTextLength: Int, expanding: Bool, matchingPeers: Set<ObjectIdentifier>? = nil
    ) {
        let keepInlineProse = expanding && matchingPeers == nil
            && recoveryProseTags.contains(root.tagName().lowercased())
            && proseLength(in: root, excluding: anchor) >= 25
        // Prune at the node level: drop non-qualifying element children and loose
        // non-blank text nodes (HTMLToMarkdown renders text nodes directly, so a
        // bare "Advertisement" string between blocks would otherwise leak). The
        // anchor and qualifying element siblings stay in their original order.
        for child in root.getChildNodes() {
            if let element = child as? Element {
                if element === anchor || (keepInlineProse && !element.isBlock()) { continue }
                let keepsContent = keepAsArticleContent(element, threshold: threshold, scores: scores, minTextLength: minTextLength)
                if !keepsContent || (expanding && !isRecoveredContent(element, matchingPeers: matchingPeers)) {
                    try? element.remove()
                } else if expanding {
                    pruneRelatedLinks(in: element)
                }
            } else if let textNode = child as? TextNode {
                // MathJax can leave parts of a sentence as loose text next to
                // an equation, outside the surrounding paragraph tags.
                if !keepInlineProse, !textNode.getWholeText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !isBesideEquation(textNode) {
                    try? textNode.remove()
                }
            }
        }
    }

    /// A recovered prose wrapper can contain a nested related-links module.
    private static func pruneRelatedLinks(in root: Element) {
        var pending = [root]
        while let element = pending.popLast() {
            for child in element.children().array() {
                let signature = (attr(child, "class") + " " + attr(child, "id")).lowercased()
                if child.isBlock(), signature.contains("related"), linkDensity(child) >= 0.5 {
                    try? child.remove()
                } else {
                    pending.append(child)
                }
            }
        }
    }

    private static func isRecoveredContent(_ element: Element, matchingPeers: Set<ObjectIdentifier>?) -> Bool {
        let tag = element.tagName().lowercased()
        if unconditionalKeepTags.contains(tag) || equationTags.contains(tag) { return true }
        if let matchingPeers, !matchingPeers.contains(ObjectIdentifier(element)) { return false }
        return hasProse(in: [element], minimumLength: 25)
    }

    private struct ArticleExpansion {
        let root: Element
        let matchingPeers: Set<ObjectIdentifier>?
    }

    /// A dominant paragraph can be several wrappers away from the surrounding
    /// article. Look for a marked article or a run of similarly structured
    /// prose sections before pruning the candidate's siblings.
    private static func expandedArticleScope(from initial: Element) -> ArticleExpansion? {
        var semanticBoundary: Element? = initial
        while let ancestor = semanticBoundary, !isSemanticArticle(ancestor) {
            semanticBoundary = ancestor.parent()
        }
        guard semanticBoundary !== initial else { return nil }
        let insideArticle = semanticBoundary != nil
        var branch = initial
        // Widen for substantial missing prose, without admitting a brief
        // neighboring module to an otherwise complete extraction.
        let minimumGain = max(minArticleTextLength, text(initial).count / 4)
        for _ in 0..<8 {
            guard let parent = branch.parent(),
                  !["body", "html"].contains(parent.tagName().lowercased()) else { break }
            let semantic = parent === semanticBoundary
            let signature = (attr(parent, "class") + " " + attr(parent, "id")).lowercased()
            let names = signature.split { !$0.isLetter && !$0.isNumber }
            let named = isNamedArticle(parent) && (names.contains("body") || names.contains("content"))
            if semantic || named {
                if !containsMultipleArticles(parent, insideArticle: insideArticle),
                   hasProse(in: [parent], excluding: initial, minimumLength: minimumGain) {
                    return ArticleExpansion(root: parent, matchingPeers: nil)
                }
            } else {
                let peers = matchingProseSiblings(of: branch, in: parent)
                if peers.count >= 2, !containsMultipleArticles(parent, insideArticle: insideArticle),
                   hasProse(in: [branch] + peers, excluding: initial, minimumLength: minimumGain) {
                    return ArticleExpansion(root: parent, matchingPeers: Set(peers.map(ObjectIdentifier.init)))
                }
            }
            // A marked article bounds the selected story even when it has
            // too little additional content to justify widening.
            if semantic { break }
            branch = parent
        }
        return nil
    }

    private static func matchingProseSiblings(of branch: Element, in parent: Element) -> [Element] {
        let tag = branch.tagName().lowercased()
        let classes = Set(attr(branch, "class").split(whereSeparator: \.isWhitespace))
        guard ["div", "section"].contains(tag), !classes.isEmpty else { return [] }
        return parent.children().array().filter { sibling in
            sibling !== branch && sibling.tagName().lowercased() == tag
                && Set(attr(sibling, "class").split(whereSeparator: \.isWhitespace)) == classes
                && text(sibling).count >= 25 && linkDensity(sibling) < 0.25
        }
    }

    private static func containsMultipleArticles(_ root: Element, insideArticle: Bool) -> Bool {
        let articles = (try? root.select("article, [role=article]"))?.array() ?? []
        // A nonsemantic wrapper can still be inside the selected article.
        let enclosingCount = insideArticle ? 1 : 0
        return enclosingCount + articles.lazy.filter { $0 !== root }.prefix(2).count > 1
    }

    private static let recoveryProseTags: Set<String> = ["p", "pre", "li", "blockquote"]
    private static let nonNarrativeTags: Set<String> = ["header", "footer", "figure", "figcaption"]

    private static func hasProse(in roots: [Element], excluding initial: Element? = nil, minimumLength: Int) -> Bool {
        var containingInitial: Set<ObjectIdentifier> = []
        var ancestor = initial?.parent()
        while let element = ancestor {
            containingInitial.insert(ObjectIdentifier(element))
            if element === roots.first { break }
            ancestor = element.parent()
        }

        var pending = roots
        var length = 0
        while let element = pending.popLast() {
            let tag = element.tagName().lowercased()
            if element === initial || nonNarrativeTags.contains(tag) { continue }
            if recoveryProseTags.contains(tag) {
                let excluded = containingInitial.contains(ObjectIdentifier(element)) ? initial : nil
                length += min(proseLength(in: element, excluding: excluded), minimumLength)
                if length >= minimumLength { return true }
            } else {
                pending.append(contentsOf: element.children().array())
            }
        }
        return false
    }

    private static func proseLength(in element: Element, excluding initial: Element?) -> Int {
        guard let initial else {
            let length = text(element).count
            return length >= 25 && linkDensity(element) < 0.25 ? length : 0
        }

        // A list item or block quote may contain the selected subtree. Measure
        // both text and link density on the remaining material in that case.
        var prose = ""
        var links = ""
        var pending: [(node: Node, linked: Bool, closeBlock: Bool)] = [(element, false, false)]
        while let entry = pending.popLast() {
            if entry.closeBlock || entry.node === initial {
                prose.append(" ")
                if entry.linked { links.append(" ") }
            } else if let textNode = entry.node as? TextNode {
                let value = textNode.getWholeText()
                prose.append(value)
                if entry.linked { links.append(value) }
            } else if let child = entry.node as? Element {
                let tag = child.tagName().lowercased()
                if nonNarrativeTags.contains(tag) { continue }
                let linked = entry.linked || tag == "a"
                if child.isBlock() || tag == "br" {
                    prose.append(" ")
                    if linked { links.append(" ") }
                    pending.append((child, linked, true))
                }
                if tag == "a" { links.append(" ") }
                for nested in child.getChildNodes().reversed() {
                    pending.append((nested, linked, false))
                }
            }
        }
        let length = StringUtil.normaliseWhitespace(prose).trimmingCharacters(in: .whitespacesAndNewlines).count
        let linkLength = StringUtil.normaliseWhitespace(links).trimmingCharacters(in: .whitespacesAndNewlines).count
        return length >= 25 && Double(linkLength) / Double(length) < 0.25 ? length : 0
    }

    /// Returns the `<table>` enclosing a table-structure element (or the element
    /// itself if it is a `<table>`); `nil` for non-table elements.
    private static func enclosingTable(of element: Element) -> Element? {
        let tag = element.tagName().lowercased()
        if tag == "table" { return element }
        guard tableSectionTags.contains(tag) else { return nil }
        var current = element.parent()
        while let node = current {
            if node.tagName().lowercased() == "table" { return node }
            current = node.parent()
        }
        return nil
    }

    /// Tags safe to preserve unconditionally during pruning: headings and rules
    /// are short and structural with no boilerplate risk — unlike `<ul>`/
    /// `<section>`/`<table>`/`<header>` wrappers, which may be navigation or
    /// related-link blocks and so must still pass the link-density check.
    private static let unconditionalKeepTags: Set<String> = [
        "h1", "h2", "h3", "h4", "h5", "h6", "hr",
    ]

    /// Whether an element should be kept when assembling the article (the top
    /// candidate's qualifying siblings, or — when `<body>` itself wins — body's
    /// own children). Headings/rules are always kept and a strongly-scored
    /// candidate is kept; everything else — including structural tags like
    /// `<ul>`/`<section>`/`<table>`/`<header>` — must read like content (real
    /// text, low link density), so navigation and related-link blocks are dropped
    /// rather than kept by tag alone.
    private static func keepAsArticleContent(
        _ element: Element, threshold: Double, scores: [ObjectIdentifier: Double], minTextLength: Int
    ) -> Bool {
        if unconditionalKeepTags.contains(element.tagName().lowercased()) {
            return true
        }
        if let score = scores[ObjectIdentifier(element)], score >= threshold {
            return true
        }
        let elementText = text(element)
        let qualifies = elementText.count >= minTextLength || hasMediaOrMath(element)
            || (element.tagName() == "p" && !elementText.isEmpty && isBesideEquation(element))
        return qualifies && linkDensity(element) < 0.5
    }

    private static func isBesideEquation(_ node: Node) -> Bool {
        func reachesEquation(from neighbor: Node?, step: (Node) -> Node?) -> Bool {
            var neighbor = neighbor
            while let text = neighbor as? TextNode,
                  text.getWholeText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                neighbor = step(text)
            }
            guard let element = neighbor as? Element else { return false }
            return equationTags.contains(element.tagName().lowercased())
        }
        return reachesEquation(from: node.previousSibling(), step: { $0.previousSibling() })
            || reachesEquation(from: node.nextSibling(), step: { $0.nextSibling() })
    }

    private static func hasMediaOrMath(_ element: Element) -> Bool {
        var pending = [element]
        while let current = pending.popLast() {
            switch current.tagName().lowercased() {
            case "a":
                // A textless linked image has zero text link density. Keep it
                // subject to the ordinary sibling rules instead of this fallback.
                continue
            case "picture", "video", "audio", "math", "mjx-container":
                return true
            case "img":
                if !HTMLToMarkdown.imageSource(current).isEmpty { return true }
            case "figure":
                if current.children().array().contains(where: { $0.tagName() == "figcaption" && !text($0).isEmpty }) {
                    return true
                }
            default:
                break
            }
            pending.append(contentsOf: current.children().array())
        }
        return false
    }

    // MARK: - Metadata

    private static func metadata(_ document: Document) -> (title: String?, byline: String?, excerpt: String?, siteName: String?, lang: String?) {
        var properties: [String: String] = [:]   // <meta property=...>
        var names: [String: String] = [:]         // <meta name=...> / itemprop

        for meta in (try? document.getElementsByTag("meta").array()) ?? [] {
            let content = attr(meta, "content")
            guard !content.isEmpty else { continue }
            let property = attr(meta, "property").lowercased()
            if !property.isEmpty { properties[property] = content }
            let name = attr(meta, "name").lowercased()
            if !name.isEmpty { names[name] = content }
            let itemprop = attr(meta, "itemprop").lowercased()
            if !itemprop.isEmpty { names[itemprop] = content }
        }

        func clean(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        let title = clean(properties["og:title"]) ?? clean(names["twitter:title"]) ?? clean(try? document.title())
        let byline = clean(names["author"]) ?? clean(properties["article:author"]) ?? clean(names["dc.creator"])
        let excerpt = clean(names["description"]) ?? clean(properties["og:description"])
        let siteName = clean(properties["og:site_name"])

        var lang: String?
        if let htmlElement = try? document.getElementsByTag("html").first() {
            lang = clean(try? htmlElement.attr("lang"))
        }

        return (title, byline, excerpt, siteName, lang)
    }

    // MARK: - SwiftSoup helpers

    /// All descendant elements of `root`, depth-first (snapshot, so callers can
    /// mutate the tree while iterating).
    private static func descendants(of root: Element) -> [Element] {
        var result: [Element] = []
        func walk(_ element: Element) {
            for child in element.children().array() {
                result.append(child)
                walk(child)
            }
        }
        walk(root)
        return result
    }

    /// Up to `max` ancestors, nearest first.
    private static func ancestorChain(_ element: Element, max: Int) -> [Element] {
        var chain: [Element] = []
        var current = element.parent()
        while let node = current, chain.count < max {
            chain.append(node)
            current = node.parent()
        }
        return chain
    }

    private static func text(_ element: Element) -> String {
        (try? element.text()) ?? ""
    }

    private static func attr(_ element: Element, _ key: String) -> String {
        (try? element.attr(key)) ?? ""
    }
}
