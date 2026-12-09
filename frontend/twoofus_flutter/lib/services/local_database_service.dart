import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import '../models/message.dart';

class LocalDatabaseService {
  LocalDatabaseService._();
  static final LocalDatabaseService instance = LocalDatabaseService._();

  static Database? _database;
  static const String _dbName = 'twoofus_local_cache.db';
  static const int _dbVersion = 2;
  static const _storage = FlutterSecureStorage();
  static const _cacheKey = 'offline_chat_cache_key_v2';
  static final _cipher = AesGcm.with256bits();
  Future<SecretKey>? _creatingKey;

  Future<SecretKey> _loadKey() async {
    final stored = await _storage.read(key: _cacheKey);
    if (stored != null) return SecretKey(base64Decode(stored));
    final key = await _cipher.newSecretKey();
    await _storage.write(key: _cacheKey, value: base64Encode(await key.extractBytes()));
    return key;
  }

  Future<SecretKey> _encryptionKey() async {
    try {
      return await (_creatingKey ??= _loadKey());
    } finally {
      _creatingKey = null;
    }
  }

  Future<void> preparePrivateCache() async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().where((key) => key.startsWith('cached_msg_body_'))) {
      await prefs.remove(key);
    }
    await database;
  }

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDatabase();
    return _database!;
  }

  Future<Database> _initDatabase() async {
    final databasesPath = await getDatabasesPath();
    final path = p.join(databasesPath, _dbName);

    var removedLegacyMessages = false;
    return await openDatabase(
      path,
      version: _dbVersion,
      onConfigure: (db) async {
        await db.rawQuery('PRAGMA secure_delete = ON');
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          // Both encrypted and legacy messages were cached as plaintext in v1.
          await db.delete('messages');
          removedLegacyMessages = true;
        }
      },
      onOpen: (db) async {
        if (removedLegacyMessages) {
          await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
        }
      },
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE messages (
            id INTEGER PRIMARY KEY,
            sender_id INTEGER NOT NULL,
            receiver_id INTEGER NOT NULL,
            content TEXT NOT NULL,
            created_at TEXT NOT NULL
          )
        ''');

        await db.execute('''
          CREATE INDEX idx_messages_participants_created 
          ON messages(sender_id, receiver_id, created_at)
        ''');

        await db.execute('''
          CREATE TABLE call_logs (
            id INTEGER PRIMARY KEY,
            caller_id INTEGER NOT NULL,
            receiver_id INTEGER NOT NULL,
            call_type TEXT NOT NULL,
            status TEXT NOT NULL,
            duration_seconds INTEGER DEFAULT 0,
            created_at TEXT NOT NULL
          )
        ''');

        await db.execute('''
          CREATE INDEX idx_call_logs_participants 
          ON call_logs(caller_id, receiver_id, created_at)
        ''');
      },
    );
  }

  /// Encrypt message bodies and attachments before writing them to SQLite.
  Future<void> saveMessages(List<Message> messages, {
    (int, int)? replaceConversation,
  }) async {
    if (messages.isEmpty && replaceConversation == null) return;
    try {
      final db = await database;
      final key = messages.isEmpty ? null : await _encryptionKey();
      final rows = <Map<String, Object?>>[];

      for (final m in messages) {
        final sealed = await _cipher.encrypt(
          utf8.encode(jsonEncode(m.toJson())),
          secretKey: key!,
          aad: utf8.encode('${m.id}:${m.senderId}:${m.receiverId}'),
        );
        rows.add({
          'id': m.id,
          'sender_id': m.senderId,
          'receiver_id': m.receiverId,
          'content': base64Encode(sealed.concatenation()),
          'created_at': m.createdAt.toIso8601String(),
        });
      }

      await db.transaction((txn) async {
        if (replaceConversation case (final me, final partner)) {
          await txn.delete(
            'messages',
            where: '(sender_id = ? AND receiver_id = ?) OR (sender_id = ? AND receiver_id = ?)',
            whereArgs: [me, partner, partner, me],
          );
        }
        final batch = txn.batch();
        for (final row in rows) {
          batch.insert('messages', row, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      });
    } catch (_) {}
  }

  /// Upsert a single message
  Future<void> saveMessage(Message message) async {
    await saveMessages([message]);
  }

  /// Retrieve all cached messages for a conversation
  Future<List<Message>> getCachedMessages({
    required int myId,
    required int partnerId,
  }) async {
    try {
      final db = await database;
      final rows = await db.rawQuery('''
        SELECT * FROM messages
        WHERE (sender_id = ? AND receiver_id = ?)
           OR (sender_id = ? AND receiver_id = ?)
        ORDER BY created_at ASC
      ''', [myId, partnerId, partnerId, myId]);

      if (rows.isEmpty) return [];
      final key = await _encryptionKey();
      final messages = <Message>[];
      for (final row in rows) {
        try {
          final box = SecretBox.fromConcatenation(
            base64Decode(row['content'] as String),
            nonceLength: _cipher.nonceLength,
            macLength: _cipher.macAlgorithm.macLength,
          );
          final aad = utf8.encode("${row['id']}:${row['sender_id']}:${row['receiver_id']}");
          final bytes = await _cipher.decrypt(box, secretKey: key, aad: aad);
          messages.add(Message.fromJson(jsonDecode(utf8.decode(bytes))));
        } on Exception {
          // A corrupt row should not hide the rest of the conversation.
        }
      }
      return messages;
    } catch (_) {
      return [];
    }
  }

  /// Delete a single message from the local database
  Future<int> deleteMessage(int messageId) async {
    try {
      final db = await database;
      return await db.delete(
        'messages',
        where: 'id = ?',
        whereArgs: [messageId],
      );
    } catch (_) {
      return 0;
    }
  }

  /// Upsert call logs
  Future<void> saveCallLogs(List<dynamic> logs) async {
    if (logs.isEmpty) return;
    try {
      final db = await database;
      final batch = db.batch();

      for (final l in logs) {
        if (l is! Map) continue;
        final id = l['id'];
        if (id == null) continue;

        batch.insert(
          'call_logs',
          {
            'id': id,
            'caller_id': l['caller_id'] ?? 0,
            'receiver_id': l['receiver_id'] ?? 0,
            'call_type': l['call_type'] ?? 'audio',
            'status': l['status'] ?? 'completed',
            'duration_seconds': l['duration_seconds'] ?? 0,
            'created_at': l['created_at']?.toString() ?? DateTime.now().toIso8601String(),
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }

      await batch.commit(noResult: true);
    } catch (_) {}
  }

  /// Retrieve cached call logs for a conversation
  Future<List<Map<String, dynamic>>> getCachedCallLogs({
    required int myId,
    required int partnerId,
  }) async {
    try {
      final db = await database;
      final rows = await db.rawQuery('''
        SELECT * FROM call_logs
        WHERE (caller_id = ? AND receiver_id = ?)
           OR (caller_id = ? AND receiver_id = ?)
        ORDER BY created_at ASC
      ''', [myId, partnerId, partnerId, myId]);

      return rows.map((r) => Map<String, dynamic>.from(r)).toList();
    } catch (_) {
      return [];
    }
  }

  /// Delete a call log by its call ID
  Future<int> deleteCallLog(int callId) async {
    try {
      final db = await database;
      return await db.delete(
        'call_logs',
        where: 'id = ?',
        whereArgs: [callId],
      );
    } catch (_) {
      return 0;
    }
  }

  /// Wipe all local SQLite cached records (e.g., on full account reset)
  Future<void> clearAll() async {
    try {
      final db = await database;
      await db.delete('messages');
      await db.delete('call_logs');
    } catch (_) {}
  }
}

