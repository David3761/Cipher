import 'dart:io';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'tables.dart';

part 'app_database.g.dart';

@DriftDatabase(tables: [Contacts, Messages, Groups, GroupMembers, GroupMessages, GroupReadReceipts, MyProfile])
class AppDatabase extends _$AppDatabase {
  AppDatabase(String publicKey, String encryptionKey)
    : super(_openConnection(publicKey, encryptionKey)) {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  }

  @override
  int get schemaVersion => 12;

  @override
  MigrationStrategy get migration {
    return MigrationStrategy(
      onCreate: (Migrator m) async {
        await m.createAll();
      },
      onUpgrade: (Migrator m, int from, int to) async {
        if (from < 2) {
          await m.createTable(messages);
        }
        if (from < 3) {
          await m.addColumn(messages, messages.readAt);
        }
        if (from < 4) {
          await m.addColumn(contacts, contacts.disappearingAfterSeconds);
        }
        if (from < 5) {
          await m.addColumn(contacts, contacts.status);
        }
        if (from < 6) {
          await m.addColumn(contacts, contacts.isQrInitiated);
        }
        if (from < 7) {
          await m.createTable(groups);
          await m.createTable(groupMembers);
          await m.createTable(groupMessages);
        }
        if (from < 8) {
          await m.createTable(groupReadReceipts);
        }
        if (from < 9) {
          await customStatement(
            'ALTER TABLE contacts ADD COLUMN profile_picture BLOB',
          );
        }
        if (from < 10) {
          await customStatement(
            'ALTER TABLE groups ADD COLUMN profile_picture BLOB',
          );
        }
        if (from < 11) {
          await customStatement(
            'CREATE TABLE IF NOT EXISTS my_profile (id INTEGER NOT NULL DEFAULT 1 PRIMARY KEY, profile_picture BLOB)',
          );
        }
        if (from < 12) {
          await m.addColumn(groups, groups.inviteToken);
        }
      },
      beforeOpen: (details) async {
        await customStatement('PRAGMA foreign_keys = ON');
      },
    );
  }
}

/// Throws unless SQLite3 Multiple Ciphers is linked. Plain SQLite ignores
/// `PRAGMA key` silently and would create the database unencrypted.
void _assertEncryptionAvailable(sqlite.Database rawDb) {
  try {
    rawDb.select('SELECT sqlite3mc_version();');
    return;
  } on sqlite.SqliteException {
    if (rawDb.select('PRAGMA cipher;').isNotEmpty) return;
  }
  throw StateError('Database encryption is unavailable; refusing to open.');
}

LazyDatabase _openConnection(String publicKey, String encryptionKey) {
  return LazyDatabase(() async {
    final dbFolder = await getApplicationDocumentsDirectory();
    final file = File(p.join(dbFolder.path, 'secure_chat_$publicKey.sqlite'));

    return NativeDatabase.createInBackground(
      file,
      setup: (rawDb) {
        final escapedKey = encryptionKey.replaceAll("'", "''");

        rawDb.execute("PRAGMA key = '$escapedKey';");

        _assertEncryptionAvailable(rawDb);

        rawDb.execute("SELECT count(*) FROM sqlite_master;");
        rawDb.execute('PRAGMA secure_delete = ON;');
      },
    );
  });
}
