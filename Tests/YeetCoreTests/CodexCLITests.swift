import Foundation
import Testing
@testable import YeetCore

@Test func codexCatalogUsesSlugsAndSkipsHiddenModels() {
    let body = #"{"models":[{"slug":"gpt-5","context_window":272000},{"slug":"internal","visibility":"hide"},{"slug":"gpt-5"}]}"#
    let models = CodexCLIProvider.parseModels(Data(body.utf8))
    #expect(models.map(\.id) == ["gpt-5"])
    #expect(models.first?.contextWindow == 272000)
}
