import Testing
@testable import PicoDocs

struct AuthoringKeynoteReviewTests {
    @Test func overlappingKeynoteMatch() throws {
        let data = try Authoring.keyx(.init([.init("aaa")]))
        #expect(throws: (any Error).self) {
            try Authoring.editKeyx(.replace(slide: 1, find: "aa", with: "xy"), in: data)
        }
    }
}
