import Foundation

/// One value as SQLite stores it.
public enum SQLiteValue: Hashable, Sendable {
  case integer(Int64)
  case real(Double)
  case text(String)
  case blob(Data)
  case null

  var shown: String {
    switch self {
    case .integer(let value): "INTEGER \(value)"
    case .real(let value): "REAL \(value)"
    case .text(let value): "TEXT '\(value)'"
    case .blob(let value): "a BLOB of \(value.count) bytes"
    case .null: "NULL"
    }
  }
}

/// Internal, so the set is closed: `SQL`'s interpolations and `SQLiteRow`'s subscripts name each type.
protocol SQLiteConvertible: Sendable {
  var sqliteValue: SQLiteValue { get throws(SQLiteError) }
  init?(sqliteValue: SQLiteValue)
  static var sqliteTypeName: String { get }
}

extension SQLiteValue: SQLiteConvertible {
  var sqliteValue: SQLiteValue { self }
  init?(sqliteValue: SQLiteValue) { self = sqliteValue }
  static var sqliteTypeName: String { "SQLiteValue" }
}

extension Int64: SQLiteConvertible {
  var sqliteValue: SQLiteValue { .integer(self) }
  init?(sqliteValue: SQLiteValue) {
    guard case .integer(let value) = sqliteValue else { return nil }
    self = value
  }
  static var sqliteTypeName: String { "Int64" }
}

extension Int: SQLiteConvertible {
  var sqliteValue: SQLiteValue { .integer(Int64(self)) }
  init?(sqliteValue: SQLiteValue) {
    guard case .integer(let value) = sqliteValue, let int = Int(exactly: value) else { return nil }
    self = int
  }
  static var sqliteTypeName: String { "Int" }
}

extension Double: SQLiteConvertible {
  var sqliteValue: SQLiteValue { .real(self) }
  /// An INTEGER too, where a Double holds it exactly: an aggregate of integers comes back INTEGER.
  init?(sqliteValue: SQLiteValue) {
    switch sqliteValue {
    case .real(let value): self = value
    case .integer(let value):
      guard let double = Double(exactly: value) else { return nil }
      self = double
    default: return nil
    }
  }
  static var sqliteTypeName: String { "Double" }
}

extension Bool: SQLiteConvertible {
  var sqliteValue: SQLiteValue { .integer(self ? 1 : 0) }
  init?(sqliteValue: SQLiteValue) {
    switch sqliteValue {
    case .integer(0): self = false
    case .integer(1): self = true
    default: return nil
    }
  }
  static var sqliteTypeName: String { "Bool" }
}

extension String: SQLiteConvertible {
  var sqliteValue: SQLiteValue { .text(self) }
  init?(sqliteValue: SQLiteValue) {
    guard case .text(let value) = sqliteValue else { return nil }
    self = value
  }
  static var sqliteTypeName: String { "String" }
}

extension Data: SQLiteConvertible {
  var sqliteValue: SQLiteValue { .blob(self) }
  init?(sqliteValue: SQLiteValue) {
    guard case .blob(let value) = sqliteValue else { return nil }
    self = value
  }
  static var sqliteTypeName: String { "Data" }
}

extension Date: SQLiteConvertible {
  var sqliteValue: SQLiteValue {
    get throws(SQLiteError) {
      guard let text = StoredTime.text(self) else {
        throw .dateOutOfRange(self, sql: "", valueNumber: 0)
      }
      return .text(text)
    }
  }
  init?(sqliteValue: SQLiteValue) {
    guard case .text(let text) = sqliteValue, let date = StoredTime.date(text) else { return nil }
    self = date
  }
  static var sqliteTypeName: String { "Date" }
}

/// GRDB's stored form of a Date, byte for byte: the millisecond rounded half up, as GRDB's DateFormatter writes it, in
/// the proleptic Gregorian calendar, which GRDB's agrees with from 1583 on. Years 1601 to 9999 alone: outside them
/// GRDB counts by the Julian calendar or writes five digits. A text reads back as the double nearest its millisecond
/// (one correctly rounded division). GRDB 7.12.1 reads back the same double except within 2^22 seconds (48.5 days)
/// of 2001-01-01, where its Date, made by Foundation's Calendar from components with a nanosecond field, is up to
/// 4.7e-10 seconds off (measured on Linux x86_64). Tests/TestSupport/Goldens/grdb-dates.tsv is GRDB's own text and
/// read-back for 9,009 instants; the five it has in that span GRDB reads back as the nearest double too.
enum StoredTime {
  private static let millisecondsFrom1970To1601: Int64 = -11_644_473_600_000
  private static let millisecondsFrom1970ToEndOf9999: Int64 = 253_402_300_799_999
  private static let secondsFrom1970To2001: Int64 = 978_307_200

  static func text(_ date: Date) -> String? {
    let scaled =
      ((date.timeIntervalSinceReferenceDate + Double(secondsFrom1970To2001)) * 1000 + 0.5).rounded(
        .down)
    guard scaled >= Double(millisecondsFrom1970To1601),
      scaled <= Double(millisecondsFrom1970ToEndOf9999)
    else { return nil }
    let ms = Int64(scaled)
    let (dayCount, msOfDay) = ms.quotientAndRemainder(dividingBy: 86_400_000)
    let (days, inDay) = msOfDay < 0 ? (dayCount - 1, msOfDay + 86_400_000) : (dayCount, msOfDay)
    let (year, month, day) = civilFromDays(days)
    let bytes =
      digits(year, count: 4) + [45] + digits(month, count: 2) + [45] + digits(day, count: 2) + [32]
      + digits(inDay / 3_600_000, count: 2) + [58] + digits(inDay / 60_000 % 60, count: 2) + [58]
      + digits(inDay / 1000 % 60, count: 2) + [46] + digits(inDay % 1000, count: 3)
    return String(decoding: bytes, as: UTF8.self)
  }

  static func date(_ text: String) -> Date? {
    let bytes = Array(text.utf8)
    guard bytes.count == 23, bytes[4] == 45, bytes[7] == 45, bytes[10] == 32, bytes[13] == 58,
      bytes[16] == 58, bytes[19] == 46
    else {
      return nil
    }
    func number(at places: Range<Int>) -> Int64? {
      var value: Int64 = 0
      for byte in bytes[places] {
        guard byte >= 48, byte <= 57 else { return nil }
        value = value * 10 + Int64(byte - 48)
      }
      return value
    }
    guard let year = number(at: 0..<4), let month = number(at: 5..<7), let day = number(at: 8..<10),
      let hour = number(at: 11..<13),
      let minute = number(at: 14..<16), let second = number(at: 17..<19),
      let milli = number(at: 20..<23),
      year >= 1601, (1...12).contains(month), day >= 1, day <= daysIn(month, of: year), hour < 24,
      minute < 60,
      second < 60
    else { return nil }
    let ms =
      (daysFromCivil(year: year, month: month, day: day) * 86_400 + hour * 3600 + minute * 60
        + second) * 1000 + milli
    return Date(timeIntervalSinceReferenceDate: Double(ms - secondsFrom1970To2001 * 1000) / 1000)
  }

  private static func digits(_ value: Int64, count: Int) -> [UInt8] {
    var out = [UInt8](repeating: 48, count: count)
    var rest = value
    for i in stride(from: count - 1, through: 0, by: -1) {
      out[i] = UInt8(48 + rest % 10)
      rest /= 10
    }
    return out
  }

  private static func daysIn(_ month: Int64, of year: Int64) -> Int64 {
    switch month {
    case 2: year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
    case 4, 6, 9, 11: 30
    default: 31
    }
  }

  /// H. Hinnant's days_from_civil.
  private static func daysFromCivil(year y0: Int64, month m: Int64, day d: Int64) -> Int64 {
    let y = m <= 2 ? y0 - 1 : y0
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146_097 + doe - 719_468
  }

  /// H. Hinnant's civil_from_days.
  private static func civilFromDays(_ z0: Int64) -> (Int64, Int64, Int64) {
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
