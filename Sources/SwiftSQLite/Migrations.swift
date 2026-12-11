// The migrator of the smallest kind: named steps applied in order, each in a write of its own, recorded in the table
// GRDB's DatabaseMigrator keeps (`grdb_migrations`, its one column `identifier`), so a file GRDB migrated reads as
// migrated here, and the other way round.

/// One named step of a schema's history.
public struct SQLiteMigration: Sendable {
  public let name: String
  let step: @Sendable (SQLiteWriteTx) throws -> Void

  public init(_ name: String, _ step: @escaping @Sendable (SQLiteWriteTx) throws -> Void) {
    self.name = name
    self.step = step
  }
}

/// GRDB's own statement, byte for byte, so the schema's text is the same whichever made the table.
private let table =
  "CREATE TABLE IF NOT EXISTS grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)"

extension SQLiteDatabase {
  /// Applies the steps of `migrations` the file does not hold, in order, each in a write of its own that records its
  /// name. Refuses, before writing anything, a list with a name twice and a file holding a step the list lacks.
  public func migrate(_ migrations: [SQLiteMigration]) async throws {
    var seen: Set<String> = []
    for migration in migrations where !seen.insert(migration.name).inserted {
      throw SQLiteError.duplicateMigration(migration.name)
    }
    let applied = try await appliedMigrations()
    let unknown = applied.filter { !seen.contains($0) }
    guard unknown.isEmpty else { throw SQLiteError.unknownMigrations(unknown) }
    for migration in migrations where !applied.contains(migration.name) {
      try await write { tx in
        try tx.execute(table)
        // another process may have applied it since the list above was read
        guard
          try tx.row(
            "SELECT 1 AS \"x\" FROM \"grdb_migrations\" WHERE \"identifier\" = ?", [migration.name])
            == nil
        else { return }
        try migration.step(tx)
        try tx.execute(
          "INSERT INTO \"grdb_migrations\" (\"identifier\") VALUES (?)", [migration.name])
      }
    }
  }

  /// The names of the steps the file holds, in the order they were applied; none for a file never migrated.
  public func appliedMigrations() async throws -> [String] {
    try await read { tx in
      guard
        try tx.row(
          "SELECT 1 AS \"x\" FROM \"sqlite_schema\" WHERE \"type\" = 'table' AND \"name\" = 'grdb_migrations'"
        )
          != nil
      else { return [] }
      return try tx.rows("SELECT \"identifier\" FROM \"grdb_migrations\" ORDER BY \"rowid\"").map {
        row in
        try row["identifier"]
      }
    }
  }
}
