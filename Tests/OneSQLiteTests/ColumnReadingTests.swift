import Foundation
import Testing

@testable import OneSQLite

@Suite struct ColumnReadingTests {
  @Test func aTextSQLiteHasNoMemoryForIsNoEmptyText() {
    unsafe #expect(ColumnReading.text(nil, count: 0) == .outOfMemory)
  }

  @Test func aBlobSQLiteHasNoMemoryForIsNoEmptyBlob() {
    unsafe #expect(ColumnReading.blob(nil, count: 3) == .outOfMemory)
    unsafe #expect(ColumnReading.blob(nil, count: 0) == .value(.blob(Data())))
  }
}
