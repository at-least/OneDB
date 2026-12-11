// The values a statement binds and a row holds: SQLite's five storage classes, and the one protocol a Swift type
// converts through, both ways.
import Foundation

/// One value as SQLite stores it.
public enum SQLiteValue: Hashable, Sendable {
  case integer(Int64)
  case real(Double)
  case text(String)
  case blob(Data)
  case null

  /// The storage class's name, as an error names what it found.
  var storageClass: String {
    switch self {
    case .integer: "INTEGER"
    case .real: "REAL"
    case .text: "TEXT"
    case .blob: "BLOB"
    case .null: "NULL"
    }
  }
}

/// A Swift type bound to a statement's parameter and read from a row's column: a closed set (`closedSet`). A value that does not fit the type
/// is refused, never turned into a zero or an empty string: `init?(sqliteValue:)` answers nil, and the row's reading
/// throws `SQLiteError.mismatch` naming the column and the SQL. NULL is read only into an Optional
/// (`let x: Int64? = try row["x"]`), and bound as Swift's `nil`.
public protocol SQLiteConvertible: Sendable {
  /// The value bound for this one.
  var sqliteValue: SQLiteValue { get throws(SQLiteError) }
  /// This type's value from a stored one, or nil when the stored one does not fit.
  init?(sqliteValue: SQLiteValue)
  /// What a mismatch names as the type asked for.
  static var sqliteTypeName: String { get }
  /// What closes the set: only this package can make the value, so only its types conform. A type of a caller's own
  /// is bound and read through one of them (an id's `rawValue`, an enum's `rawValue`).
  static var closedSet: SQLiteClosedSet { get }
}

/// The mark of the types this package binds and reads: Int64, Int, Double, Bool, String, Data, Date, SQLiteValue.
public struct SQLiteClosedSet: Sendable {}

extension SQLiteValue: SQLiteConvertible {
  public var sqliteValue: SQLiteValue { self }
  public init?(sqliteValue: SQLiteValue) { self = sqliteValue }
  public static var sqliteTypeName: String { "SQLiteValue" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

extension Int64: SQLiteConvertible {
  public var sqliteValue: SQLiteValue { .integer(self) }
  /// An INTEGER only: a REAL is refused, never truncated.
  public init?(sqliteValue: SQLiteValue) {
    guard case .integer(let value) = sqliteValue else { return nil }
    self = value
  }
  public static var sqliteTypeName: String { "Int64" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

extension Int: SQLiteConvertible {
  public var sqliteValue: SQLiteValue { .integer(Int64(self)) }
  public init?(sqliteValue: SQLiteValue) {
    guard case .integer(let value) = sqliteValue, let int = Int(exactly: value) else { return nil }
    self = int
  }
  public static var sqliteTypeName: String { "Int" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

extension Double: SQLiteConvertible {
  public var sqliteValue: SQLiteValue { .real(self) }
  /// A REAL, or an INTEGER a Double holds exactly (an aggregate of integers comes back INTEGER).
  public init?(sqliteValue: SQLiteValue) {
    switch sqliteValue {
    case .real(let value): self = value
    case .integer(let value):
      guard let double = Double(exactly: value) else { return nil }
      self = double
    default: return nil
    }
  }
  public static var sqliteTypeName: String { "Double" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

extension Bool: SQLiteConvertible {
  public var sqliteValue: SQLiteValue { .integer(self ? 1 : 0) }
  /// The INTEGER 0 or 1 alone, as SQLite's comparisons and EXISTS give them.
  public init?(sqliteValue: SQLiteValue) {
    switch sqliteValue {
    case .integer(0): self = false
    case .integer(1): self = true
    default: return nil
    }
  }
  public static var sqliteTypeName: String { "Bool" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

extension String: SQLiteConvertible {
  public var sqliteValue: SQLiteValue { .text(self) }
  /// TEXT only: a BLOB is refused.
  public init?(sqliteValue: SQLiteValue) {
    guard case .text(let value) = sqliteValue else { return nil }
    self = value
  }
  public static var sqliteTypeName: String { "String" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

extension Data: SQLiteConvertible {
  public var sqliteValue: SQLiteValue { .blob(self) }
  /// BLOB only: TEXT is refused.
  public init?(sqliteValue: SQLiteValue) {
    guard case .blob(let value) = sqliteValue else { return nil }
    self = value
  }
  public static var sqliteTypeName: String { "Data" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

extension Date: SQLiteConvertible {
  /// TEXT `YYYY-MM-DD HH:MM:SS.SSS` UTC, GRDB's stored form, byte for byte: the millisecond rounded half up, as GRDB's
  /// DateFormatter writes it. Years 1601 to 9999 alone: outside them GRDB counts by the Julian calendar or writes
  /// five digits, and a stored time is refused rather than written in another shape.
  public var sqliteValue: SQLiteValue {
    get throws(SQLiteError) {
      guard let text = StoredTime.text(self) else { throw .dateOutOfRange(self) }
      return .text(text)
    }
  }
  /// TEXT in exactly that shape, a day the calendar has; the Date GRDB reads from it, bit for bit.
  public init?(sqliteValue: SQLiteValue) {
    guard case .text(let text) = sqliteValue, let date = StoredTime.date(text) else { return nil }
    self = date
  }
  public static var sqliteTypeName: String { "Date (TEXT YYYY-MM-DD HH:MM:SS.SSS)" }
  public static var closedSet: SQLiteClosedSet { SQLiteClosedSet() }
}

/// GRDB's stored form of a Date, in integer arithmetic (the proleptic Gregorian calendar, which GRDB's agrees with
/// from 1583 on): the goldens Tests/SwiftSQLiteTests/Goldens/grdb-dates.tsv are GRDB 7.12.1's own text and read-back.
enum StoredTime {
  /// Milliseconds since 1970 of 1601-01-01 00:00:00.000 and 9999-12-31 23:59:59.999.
  static let first: Int64 = -11_644_473_600_000
  static let last: Int64 = 253_402_300_799_999
  static let secondsFrom1970To2001: Int64 = 978_307_200

  static func text(_ date: Date) -> String? {
    let scaled =
      ((date.timeIntervalSinceReferenceDate + Double(secondsFrom1970To2001)) * 1000 + 0.5).rounded(
        .down)
    guard scaled >= Double(first), scaled <= Double(last) else { return nil }
    let ms = Int64(scaled)
    let (dayCount, msOfDay) = ms.quotientAndRemainder(dividingBy: 86_400_000)
    let (days, inDay) = msOfDay < 0 ? (dayCount - 1, msOfDay + 86_400_000) : (dayCount, msOfDay)
    let (year, month, day) = civil(days)
    let bytes =
      digits(year, 4) + [45] + digits(month, 2) + [45] + digits(day, 2) + [32]
      + digits(inDay / 3_600_000, 2) + [58] + digits(inDay / 60_000 % 60, 2) + [58]
      + digits(inDay / 1000 % 60, 2) + [46] + digits(inDay % 1000, 3)
    return String(decoding: bytes, as: UTF8.self)
  }

  static func date(_ text: String) -> Date? {
    let u = Array(text.utf8)
    guard u.count == 23, u[4] == 45, u[7] == 45, u[10] == 32, u[13] == 58, u[16] == 58, u[19] == 46
    else {
      return nil
    }
    func number(_ from: Int, _ to: Int) -> Int64? {
      var value: Int64 = 0
      for byte in u[from..<to] {
        guard byte >= 48, byte <= 57 else { return nil }
        value = value * 10 + Int64(byte - 48)
      }
      return value
    }
    guard let year = number(0, 4), let month = number(5, 7), let day = number(8, 10),
      let hour = number(11, 13),
      let minute = number(14, 16), let second = number(17, 19), let milli = number(20, 23),
      year >= 1601, (1...12).contains(month), day >= 1, day <= daysIn(month, year), hour < 24,
      minute < 60,
      second < 60
    else { return nil }
    let ms = (days(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second) * 1000 + milli
    return Date(timeIntervalSinceReferenceDate: Double(ms - secondsFrom1970To2001 * 1000) / 1000)
  }

  private static func digits(_ value: Int64, _ count: Int) -> [UInt8] {
    var out = [UInt8](repeating: 48, count: count)
    var rest = value
    for i in stride(from: count - 1, through: 0, by: -1) {
      out[i] = UInt8(48 + rest % 10)
      rest /= 10
    }
    return out
  }

  private static func daysIn(_ month: Int64, _ year: Int64) -> Int64 {
    switch month {
    case 2: year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
    case 4, 6, 9, 11: 30
    default: 31
    }
  }

  /// Days since 1970-01-01 of a civil date (H. Hinnant's days_from_civil).
  private static func days(_ y0: Int64, _ m: Int64, _ d: Int64) -> Int64 {
    let y = m <= 2 ? y0 - 1 : y0
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146_097 + doe - 719_468
  }

  /// The civil date of a day since 1970-01-01 (H. Hinnant's civil_from_days).
  private static func civil(_ z0: Int64) -> (Int64, Int64, Int64) {
    let z = z0 + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let doe = z - era * 146_097
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp < 10 ? mp + 3 : mp - 9
    return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
  }
}
