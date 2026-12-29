import BerryDriverKit
import Testing

@Suite("Tables that are asked for one by one")
struct TableLooksTests {
    @Test func partsOfAReadingShareOneNumber() {
        let looks = TableLooks()
        #expect([30, 30, 30].map { looks.take($0) } == [30, 20, 0])
        #expect(TableLooks(3).take(2) == 2 && TableLooks(3).take(-1) == 0)
    }
}
