import AppKit
import Defaults
import Testing
@testable import Clipboard

// A store with the tables SwiftData created for the previous models.
@MainActor
struct LegacyStore {
  let database: SQLiteDatabase

  init(directory: URL) throws {
    database = try SQLiteDatabase(url: directory.appending(path: LegacyStoreMigrator.legacyName))
    try database.execute("""
      PRAGMA journal_mode = WAL;
      CREATE TABLE ZHISTORYITEM ( Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZNUMBEROFCOPIES INTEGER,
        ZFIRSTCOPIEDAT TIMESTAMP, ZLASTCOPIEDAT TIMESTAMP, ZAPPLICATION VARCHAR, ZPIN VARCHAR, ZTITLE VARCHAR ,
        ZCONTENTFINGERPRINT VARCHAR);
      CREATE TABLE ZHISTORYITEMCONTENT ( Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZITEM INTEGER,
        ZTYPE VARCHAR, ZVALUE BLOB );
      CREATE INDEX ZHISTORYITEMCONTENT_ZITEM_INDEX ON ZHISTORYITEMCONTENT (ZITEM);
      CREATE TABLE ZSNIPPET ( Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZISCODE INTEGER,
        ZCREATEDAT TIMESTAMP, ZLASTUSEDAT TIMESTAMP, ZUPDATEDAT TIMESTAMP, ZCONTENT VARCHAR, ZNAME VARCHAR );
      """)
  }

  func addItem(
    _ id: Int64,
    title: String,
    pin: String? = nil,
    copies: Int64 = 1,
    copiedAt: Date = Date(timeIntervalSinceReferenceDate: 700_000_000),
    application: String? = "com.apple.Terminal",
    contents: [(NSPasteboard.PasteboardType, Data?)]
  ) throws {
    try database.run(
      """
      INSERT INTO ZHISTORYITEM (Z_PK, Z_ENT, Z_OPT, ZNUMBEROFCOPIES, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZAPPLICATION, ZPIN,
        ZTITLE, ZCONTENTFINGERPRINT) VALUES (?, 1, 1, ?, ?, ?, ?, ?, ?, '')
      """,
      .integer(id), .integer(copies), .real(copiedAt.timeIntervalSinceReferenceDate - 60),
      .real(copiedAt.timeIntervalSinceReferenceDate), .optional(application), .optional(pin), .text(title)
    )
    for (type, value) in contents {
      try database.run(
        "INSERT INTO ZHISTORYITEMCONTENT (Z_ENT, Z_OPT, ZITEM, ZTYPE, ZVALUE) VALUES (2, 1, ?, ?, ?)",
        .integer(id), .text(type.rawValue), value.map { .blob($0) } ?? .null
      )
    }
  }

  func addSnippet(name: String, content: String, isCode: Bool) throws {
    try database.run(
      "INSERT INTO ZSNIPPET (Z_ENT, Z_OPT, ZISCODE, ZCREATEDAT, ZUPDATEDAT, ZCONTENT, ZNAME) VALUES (3, 1, ?, 1000, 2000, ?, ?)",
      .integer(isCode ? 1 : 0), .text(content), .text(name)
    )
  }
}

extension SharedStateTests {
  @MainActor
  final class StorageMigrationTests {
    let string = NSPasteboard.PasteboardType.string
    let html = NSPasteboard.PasteboardType.html

    @Test("Migrates items, pins, snippets and payloads from the legacy store")
    func migratesLegacyStore() async throws {
      let directory = try TestStorage.makeDirectory("Migration")
      defer { try? FileManager.default.removeItem(at: directory) }

      let png = TestStorage.png(width: 600, height: 400)
      do {
        let legacy = try LegacyStore(directory: directory)
        try legacy.addItem(1, title: "pinned text", pin: "b", copies: 3, contents: [(string, Data("pinned text".utf8))])
        try legacy.addItem(2, title: "", contents: [(.png, png), (.source, Data("com.apple.screenshot".utf8))])
        try legacy.addItem(3, title: "rich", contents: [(html, Data("<b>rich</b>".utf8)), (string, Data("rich".utf8))])
        try legacy.addItem(4, title: "empty value", contents: [(string, nil), (.fromApp, Data())])
        try legacy.addSnippet(name: "Greeting", content: "Hello", isCode: false)
        try legacy.addSnippet(name: "Code", content: "let x = 1", isCode: true)
      }

      try await TestStorage.with(directory: directory) { _ in
        // `TestStorage` opens the store without migrating; this is the launch that migrates.
        let storage = Storage(directory: directory)
        Storage.shared = storage
        try await History.shared.load()

        #expect(storage.count() == 4)
        let pinned = try #require(storage.pinnedItems().first)
        #expect(pinned.pin == "b")
        #expect(pinned.numberOfCopies == 3)
        #expect(pinned.title == "pinned text")
        #expect(pinned.application == "com.apple.Terminal")
        #expect(pinned.lastCopiedAt == Date(timeIntervalSinceReferenceDate: 700_000_000))
        #expect(pinned.firstCopiedAt == Date(timeIntervalSinceReferenceDate: 700_000_000 - 60))

        let image = try #require(storage.items(where: "title = ''").first)
        #expect(image.imageData == png)
        #expect(image.imageContent?.fileName != nil)
        #expect(image.imageMetadata?.pixelSize == NSSize(width: 600, height: 400))
        #expect(image.contents.map(\.type) == [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.source.rawValue])

        let rich = try #require(storage.items(where: "title = 'rich'").first)
        #expect(rich.htmlData == Data("<b>rich</b>".utf8))
        #expect(rich.text == "rich")

        let empty = try #require(storage.items(where: "title = 'empty value'").first)
        #expect(empty.contents.first?.hasValue == false)
        #expect(empty.contents.last?.value == Data())

        let snippets = storage.snippets().sorted { $0.name < $1.name }
        #expect(snippets.map(\.name) == ["Code", "Greeting"])
        #expect(snippets.first?.isCode == true)

        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: LegacyStoreMigrator.legacyName).path))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: LegacyStoreMigrator.backupName).path))

        // Migrated items are found as duplicates of new copies.
        let again = History.shared.add(HistoryItem(contents: [HistoryItemContent(type: string.rawValue, value: Data("rich".utf8)), HistoryItemContent(type: html.rawValue, value: Data("<b>rich</b>".utf8))]))
        #expect(again.item.numberOfCopies == 2)
        #expect(storage.count() == 4)

        // A later launch doesn't migrate again.
        #expect(Storage(directory: directory).count() == 4)
      }
    }

    @Test("An interrupted migration resumes without duplicates")
    func resumesInterruptedMigration() async throws {
      let directory = try TestStorage.makeDirectory("Migration")
      defer { try? FileManager.default.removeItem(at: directory) }

      do {
        let legacy = try LegacyStore(directory: directory)
        for id in 1...130 {
          let date = Date(timeIntervalSinceReferenceDate: 700_000_000 + Double(id))
          try legacy.addItem(Int64(id), title: "item \(id)", copiedAt: date, contents: [(string, Data("item \(id)".utf8))])
        }
      }

      try await TestStorage.with(directory: directory) { storage in
        try LegacyStoreMigrator(storage: storage).migrate(batchLimit: 1)
        #expect(storage.count() == 50)
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: LegacyStoreMigrator.legacyName).path))
        // A payload written for the batch that the "crash" didn't commit.
        let orphan = try storage.files.write(Data(count: 100_000), type: "public.png")

        let relaunched = Storage(directory: directory)
        #expect(relaunched.count() == 130)
        let titles = try relaunched.database.query("SELECT DISTINCT title FROM items") { $0.string(0) }
        #expect(titles.count == 130)
        #expect(relaunched.removeOrphanedFiles(minimumAge: 0) == 1)
        #expect(!relaunched.files.fileNames(in: .payloads).contains(orphan))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: LegacyStoreMigrator.legacyName).path))
      }
    }

    @Test("A legacy store that cannot be read is kept")
    func keepsUnreadableLegacyStore() throws {
      let directory = try TestStorage.makeDirectory("Migration")
      defer { try? FileManager.default.removeItem(at: directory) }
      let legacyURL = directory.appending(path: LegacyStoreMigrator.legacyName)
      try Data("not a database".utf8).write(to: legacyURL)

      let storage = Storage(directory: directory)
      #expect(storage.count() == 0)
      #expect(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @Test("The backup of the legacy store is removed after the retention period")
    func removesExpiredBackup() throws {
      let directory = try TestStorage.makeDirectory("Migration")
      defer { try? FileManager.default.removeItem(at: directory) }
      do {
        let legacy = try LegacyStore(directory: directory)
        try legacy.addItem(1, title: "a", contents: [(string, Data("a".utf8))])
      }
      let backup = directory.appending(path: LegacyStoreMigrator.backupName)

      let storage = Storage(directory: directory)
      #expect(FileManager.default.fileExists(atPath: backup.path))
      #expect(Storage(directory: directory).count() == 1)
      #expect(FileManager.default.fileExists(atPath: backup.path))

      let expired = Date.now.timeIntervalSince1970 - LegacyStoreMigrator.backupRetention - 60
      try storage.setMetaValue(String(expired), for: LegacyStoreMigrator.completedKey)
      #expect(Storage(directory: directory).count() == 1)
      #expect(!FileManager.default.fileExists(atPath: backup.path))
    }

    // Set TEST_RUNNER_CLIPBOARD_LEGACY_SAMPLE=1 and place an explicitly chosen fixture at
    // LegacyStoreSample/Storage.sqlite in the test host's temporary directory.
    @Test("Migrates a real store byte for byte", .enabled(if: ProcessInfo.processInfo.environment["CLIPBOARD_LEGACY_SAMPLE"] == "1"))
    func migratesRealStore() throws {
      let sample = FileManager.default.temporaryDirectory.appending(path: "LegacyStoreSample")
      try #require(FileManager.default.fileExists(atPath: sample.appending(path: LegacyStoreMigrator.legacyName).path))

      let directory = try TestStorage.makeDirectory("Migration")
      defer { try? FileManager.default.removeItem(at: directory) }
      for name in try FileManager.default.contentsOfDirectory(atPath: sample.path) where name.hasPrefix("Storage.sqlite") {
        try FileManager.default.copyItem(at: sample.appending(path: name), to: directory.appending(path: name))
      }
      let legacy = try SQLiteDatabase(url: directory.appending(path: LegacyStoreMigrator.legacyName), readOnly: true)
      let expected = try legacy.query(
        """
        SELECT i.ZTITLE, c.ZTYPE, c.ZVALUE FROM ZHISTORYITEMCONTENT c JOIN ZHISTORYITEM i ON i.Z_PK = c.ZITEM
        ORDER BY i.Z_PK, c.Z_PK
        """
      ) { row in "\(row.optionalString(0) ?? "")|\(row.optionalString(1) ?? "")|\(ContentFingerprint.digest(row.data(2)))" }
      let itemCount = try legacy.scalar("SELECT count(*) FROM ZHISTORYITEM") ?? 0
      let snippetCount = try legacy.scalar("SELECT count(*) FROM ZSNIPPET") ?? 0

      let storage = Storage(directory: directory)
      #expect(Int64(storage.count()) == itemCount)
      #expect(Int64(storage.snippets().count) == snippetCount)
      var migrated: [String] = []
      for item in storage.items(where: "1 ORDER BY id") {
        for content in item.contents {
          migrated.append("\(item.title)|\(content.type)|\(ContentFingerprint.digest(content.hasValue ? content.value : nil))")
        }
      }
      let matches = migrated == expected
      #expect(matches)
      print("MIGRATION|real store|items \(itemCount)|contents \(expected.count)|payload files \(storage.files.fileNames(in: .payloads).count)")
    }
  }
}
