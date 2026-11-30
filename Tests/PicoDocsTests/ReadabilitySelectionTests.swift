import Foundation
import Testing
@testable import PicoDocs

struct ReadabilitySelectionTests {
    @Test("A widget-named article body keeps its prose and still prunes sharing controls")
    func schemaArticleBodySurvivesWidgetID() async throws {
        let opening = "The hotel’s maintenance crew replaced the wooden racks after discovering that the varnish concealed signs of wear."
        let ending = "Inspecting the rooms became a daily routine, and the front desk began recording when each room had been checked."
        let competing = String(repeating: "Sign up for live updates and choose a topic to follow. ", count: 12)
        let html = """
        <main><article>
          <div class="intro"><p>\(competing)</p></div>
          <div id="floating-share-widget-parent" itemprop="description articleBody">
            <p>\(opening) It took several days to repair the rooms and to make sure the replacement furniture could be easily cleaned.</p>
            <p>\(ending) The inspection log changed how the staff handed over work between shifts, because room defects could be tracked before the next guest arrived.</p>
            <div class="share-widget"><p>Discard these sharing controls and social prompts.</p></div>
          </div>
        </article></main>
        """
        let result = try await PicoDocsEngine.convert(data: Data(html.utf8), filename: "article.html")
        #expect(result.markdown().contains(opening))
        #expect(result.markdown().contains(ending))
        #expect(!result.markdown().contains("Discard these sharing controls"))
    }

    @Test("A selected editorial card keeps its topical sections without the separate feed")
    func editorialCollectionStaysTogether() async throws {
        let titles = ["River restoration", "A library after dark", "New rail timetable", "Field notes from the coast"]
        func card(_ title: String, _ copy: String) -> String {
            "<li><article><div><h3>\(title)</h3><p>\(copy)</p></div></article></li>"
        }
        let html = """
        <main>
          <div>
            <section><h2>Community</h2><ol>
              \(card(titles[0], "The new channel diverts floodwater, encourages reeds to return, and creates pools for migrating birds."))
              \(card(titles[1], "The library will open late on Thursdays so shift workers have time to collect books and use its reading rooms."))
            </ol></section>
            <div><p>Note from the editor</p></div>
            <div>
              <p>Advertisement</p><a href="#resume-section">Jump past this ad</a>
              <div class="ad"></div><div id="resume-section"></div>
            </div>
            <section><h2>Travel</h2><ul>
              \(card(titles[2], "Regional trains run hourly from tomorrow, with earlier connections at the station and longer weekend services."))
              \(card(titles[3], "A volunteer group mapped the western cliffs to document changes in nesting sites before the next winter storms."))
            </ul></section>
          </div>
          <div><h2>Chronological feed</h2><ol><li><a href="/recent">Unrelated latest preview</a></li></ol></div>
        </main>
        """
        let result = try await PicoDocsEngine.convert(data: Data(html.utf8), filename: "index.html")
        let markdown = result.markdown()
        #expect(markdown.contains("Community"))
        #expect(markdown.contains("Travel"))
        #expect(markdown.contains("Note from the editor"))
        for title in titles { #expect(markdown.contains(title)) }
        #expect(!markdown.contains("Jump past this ad"))
        #expect(!markdown.contains("Advertisement"))
        #expect(!markdown.contains("Chronological feed"))
        #expect(!markdown.contains("Unrelated latest preview"))
    }
}
