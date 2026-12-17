import CSQLite
import Foundation

/// Safe to call until it is finalized, which is the one call marked unsafe: a copy is the same statement, and none may
/// be used after. `Connection` alone makes one, on one thread at a time.
@safe struct Statement {
  private let pointer: OpaquePointer

  init(_ pointer: OpaquePointer) { unsafe self.pointer = pointer }

  @unsafe func finalize() { unsafe sqlite3_finalize(pointer) }
  func step() -> Int32 { unsafe sqlite3_step(pointer) }

  /// A statement not reset holds its connection's read of the file open.
  func resetAndClearBindings() {
    unsafe sqlite3_reset(pointer)
    unsafe sqlite3_clear_bindings(pointer)
  }

  var writes: Bool { unsafe sqlite3_stmt_readonly(pointer) == 0 }
  var isExplain: Bool { unsafe sqlite3_stmt_isexplain(pointer) != 0 }

  var columnCount: Int32 { unsafe sqlite3_column_count(pointer) }
  var columnNames: [String] {
    (0..<columnCount).map { unsafe String(cString: sqlite3_column_name(pointer, $0)) }
  }

  var parameterNames: [String?] {
    unsafe (0..<sqlite3_bind_parameter_count(pointer)).map {
      unsafe sqlite3_bind_parameter_name(pointer, $0 + 1).map { unsafe String(cString: $0) }
    }
  }

  func bind(_ value: SQLiteValue, at n: Int32) -> Int32 {
    // SQLite copies the bytes before the call returns: they are lent for that long alone
    let transient = unsafe unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    switch value {
    case .integer(let value): return unsafe sqlite3_bind_int64(pointer, n, value)
    case .real(let value): return unsafe sqlite3_bind_double(pointer, n, value)
    case .text(let value):
      var text = value
      return text.withUTF8 { utf8 in
        // a nil pointer would bind NULL: the empty string is bound from a static empty one
        guard let base = utf8.baseAddress, !utf8.isEmpty else {
          return unsafe sqlite3_bind_text64(pointer, n, "", 0, transient, UInt8(SQLITE_UTF8))
        }
        return unsafe base.withMemoryRebound(to: CChar.self, capacity: utf8.count) {
          unsafe sqlite3_bind_text64(
            pointer, n, $0, UInt64(utf8.count), transient, UInt8(SQLITE_UTF8))
        }
      }
    case .blob(let value):
      return unsafe value.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress, unsafe !bytes.isEmpty else {
          return unsafe sqlite3_bind_zeroblob(pointer, n, 0)
        }
        return unsafe sqlite3_bind_blob64(pointer, n, base, UInt64(bytes.count), transient)
      }
    case .null: return unsafe sqlite3_bind_null(pointer, n)
    }
  }

  /// Of the row stepped to, copied out of SQLite's memory, which the next step takes back.
  func value(at column: Int32) -> ColumnReading {
    switch unsafe sqlite3_column_type(pointer, column) {
    case SQLITE_INTEGER: return unsafe .value(.integer(sqlite3_column_int64(pointer, column)))
    case SQLITE_FLOAT: return unsafe .value(.real(sqlite3_column_double(pointer, column)))
    case SQLITE_TEXT:
      // the text before its count: the call that gives the text may convert it
      let text = unsafe sqlite3_column_text(pointer, column)
      return unsafe .text(text, count: Int(sqlite3_column_bytes(pointer, column)))
    case SQLITE_BLOB:
      let blob = unsafe sqlite3_column_blob(pointer, column)
      return unsafe .blob(blob, count: Int(sqlite3_column_bytes(pointer, column)))
    default: return .value(.null)
    }
  }

  func isNull(at column: Int32) -> Bool {
    unsafe sqlite3_column_type(pointer, column) == SQLITE_NULL
  }

  /// The row's column as SQLite writes it in text. Nil for NULL, and where SQLite had no memory for the text.
  func text(at column: Int32) -> String? {
    unsafe sqlite3_column_text(pointer, column).map { unsafe String(cString: $0) }
  }
}

/// What SQLite gave for a column of a row.
enum ColumnReading: Equatable {
  case value(SQLiteValue)
  case notUTF8
  case outOfMemory

  /// SQLite gives an empty TEXT an address too: none is a text it had no memory for.
  static func text(_ text: UnsafePointer<UInt8>?, count: Int) -> ColumnReading {
    guard let text = unsafe text else { return .outOfMemory }
    let bytes = unsafe UnsafeBufferPointer(start: text, count: count)
    guard let string = unsafe String(validating: bytes, as: UTF8.self) else { return .notUTF8 }
    return .value(.text(string))
  }

  /// SQLite gives an empty BLOB no address: none is one it had no memory for only where the BLOB has bytes.
  static func blob(_ blob: UnsafeRawPointer?, count: Int) -> ColumnReading {
    guard let blob = unsafe blob else { return count > 0 ? .outOfMemory : .value(.blob(Data())) }
    return unsafe .value(.blob(Data(bytes: blob, count: count)))
  }
}
