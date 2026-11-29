import Testing
@testable import YeetCore

@Suite struct SymbolsTests {
    @Test func outlineAcrossLanguages() {
        let rs = Symbols.outline(path: "a.rs", source: "pub struct Foo {\n    x: i32,\n}\nimpl Foo {\n    pub fn bar(&self) {}\n}\n// fn nope()\n")
        #expect(rs.map(\.name).contains("Foo") && rs.contains { $0.name == "bar" && $0.depth == 1 })
        #expect(!rs.contains { $0.name == "nope" })
        let py = Symbols.outline(path: "a.py", source: "class A:\n    def m(self):\n        pass\n\ndef top():\n    return \"def fake():\"\n")
        #expect(py.map(\.name) == ["A", "m", "top"])
        let ts = Symbols.outline(path: "a.ts", source: "export class C {\n  run(x: number) {\n    if (x) {}\n  }\n}\nexport const f = (a) => a\n")
        #expect(ts.map(\.name) == ["C", "run", "f"])
        let sw = Symbols.outline(path: "a.swift", source: "struct S {\n    func go() {}\n}\nfunc free() {}\n")
        #expect(sw.map(\.name) == ["S", "go", "free"])
    }

    @Test func gitReadOnlyRejectsAbbreviatedOptions() {
        #expect(!ShellPolicy.isReadOnlyInspection("git diff --ext"))
        #expect(!ShellPolicy.isReadOnlyInspection("git diff --ext-diff"))
        #expect(!ShellPolicy.isReadOnlyInspection("git grep -nOless"))
        #expect(!ShellPolicy.isReadOnlyInspection("git log --out=x"))
        #expect(ShellPolicy.isReadOnlyInspection("git log --oneline -n 5"))
    }
}
