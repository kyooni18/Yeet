import Testing
import YeetTUIScreens

@Test func copyMessageActionRetainsOriginalTextAfterMenuDismissal() {
    let message = "**한국어**\n\n    print(1)\n"
    var menu: ContextMenu? = ContextMenu(row: 3, column: 5, message: message, hasSelection: false, canPaste: true)
    let keyboard = menu?.handle(.enter)
    let mouse = menu?.action(atRow: 5, column: 7, width: 60, height: 20)
    #expect(menu?.handle(.escape) == .close)
    menu = nil

    #expect(keyboard == .pick(.copyMessage(message)))
    #expect(mouse == .copyMessage(message))
}
