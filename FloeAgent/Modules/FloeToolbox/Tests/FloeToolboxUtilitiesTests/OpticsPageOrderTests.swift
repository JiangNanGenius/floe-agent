// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeToolboxUtilities

@Suite struct OpticsPageOrderTests {
    private struct Page: Identifiable, Sendable {
        let id = UUID()
        let width, height, stride: Int
    }

    private func document() -> OpticsPageOrder<Page> {
        OpticsPageOrder { ($0.width, $0.height, $0.stride) }
    }

    @Test func identityAndPageBoxes() {
        var doc = document()
        let pages = (1...3).map { Page(width: 320, height: $0 * 80, stride: 1280) }
        for page in pages {
            let old = doc.revision
            #expect(doc.append(page) == true)
            #expect(doc.revision != old)
        }
        let saved = doc
        #expect(doc.remove(pages[1].id) == true)
        let beforeMove = doc.revision
        #expect(doc.move(pages[2].id, by: -1) == true)
        #expect(doc.revision != beforeMove)
        #expect(saved.pages.map(\.id) == pages.map(\.id))
        #expect(doc.pages.map(\.id) == [pages[2].id, pages[0].id])
        let current = doc.revision
        #expect(doc.append(pages[2]) == false)
        #expect(doc.remove(pages[1].id) == false)
        #expect(doc.move(pages[1].id, by: 1) == false)
        #expect(doc.move(pages[2].id, by: Int.min) == false)
        #expect(doc.move(pages[2].id, by: -1) == false)
        #expect(doc.revision == current)
        let boxes = doc.pages.map { OpticsPageLayout.mediaBox(width: $0.width, height: $0.height) }
        #expect(boxes.map { $0.width } == [612, 612])
        #expect(boxes.map { $0.height } == [459, 153])
        #expect(OpticsPageLayout.mediaBox(width: 8192, height: 1).height == 1)
        #expect(OpticsPageLayout.mediaBox(width: 800, height: 1000).height == 765)
    }

    @Test func appleLimitsAndRelease() {
        var doc = document()
        let old = doc.revision
        #expect(doc.append(Page(width: 8193, height: 1, stride: 32772)) == false)
        #expect(doc.append(Page(width: 1, height: 0, stride: 4)) == false)
        #expect(doc.append(Page(width: 1, height: 8192, stride: Int.max)) == false)
        #expect(doc.revision == old)
        let full = Page(width: 8192, height: 3072, stride: 32768)
        #expect(doc.append(full) == true)
        let revision = doc.revision
        #expect(doc.append(Page(width: 1, height: 1, stride: 4)) == false)
        #expect(doc.revision == revision)
        #expect(doc.remove(full.id) == true)
        for _ in 0..<24 { #expect(doc.append(Page(width: 1, height: 1, stride: 1)) == true) }
        let last = doc.revision
        #expect(doc.append(Page(width: 1, height: 1, stride: 1)) == false)
        #expect(doc.revision == last)
    }
}
