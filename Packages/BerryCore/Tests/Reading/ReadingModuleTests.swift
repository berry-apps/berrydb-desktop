import BerryCore
import BerryDriverKit
import Testing

/// The body of an `@inlinable` function takes nothing that is less than
/// public, so this compiles only while each part that it uses is public.
@inlinable
public func measures(of column: ColumnInfo, on driver: DriverID) -> [ReadingMeasure] {
    var measures = [ReadingMeasure.filled(column.name)]
    if ReadingMeasure.canMeasureLength(of: column, on: driver) { measures.append(.longest(column.name)) }
    if ReadingMeasure.canListValues(of: column, on: driver) { measures.append(.values(column.name, atMost: 20)) }
    return measures
}

@inlinable
public func isCut(_ value: String) -> Bool { value.unicodeScalars.count >= ReadingMeasure.listedCharacters }

@inlinable
public func outOfTime() -> any Error { SideReadTimedOut() }

@inlinable
public func typesToAskFor(_ columns: [ColumnInfo]) -> [String] {
    columns.map(\.declaredType).filter { CellInput.needsValueType($0) }
}

@Suite("A reading of a column from public parts")
struct ReadingModuleTests {
    private func column(_ type: String) -> ColumnInfo {
        ColumnInfo(name: "c", declaredType: type, isNullable: true, defaultValue: nil, isPrimaryKey: false)
    }

    @Test func aColumnIsAskedForWhatItTakes() {
        #expect(measures(of: column("text"), on: .postgres) == [.filled("c"), .longest("c"), .values("c", atMost: 20)])
        #expect(measures(of: column("integer"), on: .postgres) == [.filled("c"), .values("c", atMost: 20)])
        #expect(measures(of: column("xml"), on: .sqlserver) == [.filled("c")])
        // Only SQLite has columns without a type, and they can hold text.
        #expect(measures(of: column(""), on: .sqlite).contains(.longest("c")) && !measures(of: column(""), on: .postgres).contains(.longest("c")))
    }

    @Test func aTextThatIsCutIsKnownByItsLength() {
        #expect(isCut(String(repeating: "x", count: 200)) && !isCut(String(repeating: "x", count: 199)))
    }

    @Test func aReadingThatTookTooLongCanBeMade() { #expect(outOfTime() is SideReadTimedOut) }

    @Test func aTypeThatLeavesItsValuesOpenIsKnownByItsName() {
        let types = ["mood", "integer", "character varying(20)", "shop.order_state", "text[]", "money", "timestamp with time zone"]
        #expect(typesToAskFor(types.map(column)) == ["mood", "shop.order_state", "money"])
    }
}
