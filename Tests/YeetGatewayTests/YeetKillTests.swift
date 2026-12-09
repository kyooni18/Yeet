import Testing
@testable import YeetGateway

struct YeetKillTests {
    @Test func parsesTasklistCSV() {
        let rows = YeetKill.parseTasklist("\r\n\"yeet.exe\",\"1234\",\"Console\",\"1\",\"12,345 K\"\r\n\"Yeet.EXE\",\"88\",\"Services\",\"0\",\"9 K\"\r\nINFO: No tasks are running which match the specified criteria.\r\n")
        #expect(rows.map(\.pid) == [1234, 88])
    }
}
