import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../config.dart';

/// Local sqflite schema + DAO surface.
///
/// Phase 1: just the read-side mirrors of `/sync/snapshot` (customers,
/// items, defaults, discounts) plus the multi-user identity tables
/// (`users`, `device_meta`). Phase 3 adds `pending_ops` for offline
/// writes — keeping it here so the migration story is one file.
class LocalDb {
  LocalDb._();
  static final LocalDb instance = LocalDb._();

  Database? _db;

  /// Opens the DB on first call, returns the cached handle thereafter.
  Future<Database> get db async {
    final existing = _db;
    if (existing != null) return existing;
    final dir = await getApplicationDocumentsDirectory();
    final path = p.join(dir.path, 'tafaseel_mobile.db');
    _db = await openDatabase(
      path,
      version: AppConfig.dbVersion,
      onOpen: _onOpen,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
    return _db!;
  }

  /// Performance pragmas — best-effort, applied AFTER the DB opens
  /// (not in onConfigure where a failure aborts startup). Each PRAGMA
  /// runs in its own try/catch so an unrecognised one on an old
  /// SQLite build can't brick the app. WAL mode in particular has
  /// failed historically on some Samsung devices when the data file
  /// already had a hot-journal — by deferring it past `openDatabase`
  /// we don't block startup if the runtime refuses.
  Future<void> _onOpen(Database db) async {
    Future<void> tryPragma(String pragma) async {
      try { await db.execute(pragma); }
      catch (e) {
        dev.log('[db] pragma failed (ignored): $pragma — $e',
            name: 'tafaseel');
      }
    }
    await tryPragma('PRAGMA temp_store = MEMORY');
    await tryPragma('PRAGMA cache_size = -20000');
  }

  Future<void> _onCreate(Database db, int version) async {
    final batch = db.batch();

    // Registered users on this device. Multi-user concurrency: a single
    // device can hold N tokens (one per employee), each with its own
    // op_seq counter. The currently-active user is whichever row has
    // is_active=1; the user_switcher screen flips it.
    batch.execute('''
      CREATE TABLE users (
        user_id INTEGER PRIMARY KEY,
        username TEXT NOT NULL UNIQUE,
        display_name TEXT,
        token TEXT NOT NULL,
        branch_id INTEGER NOT NULL DEFAULT 0,
        comp_id INTEGER NOT NULL DEFAULT 0,
        last_active_at INTEGER NOT NULL,
        is_active INTEGER NOT NULL DEFAULT 0
      )
    ''');

    // Free-form key/value for device-wide constants. Phase 1 uses it
    // for `device_uuid` (UUID4 generated once at first launch) and
    // `last_sync_at` (server's ISO timestamp from the last snapshot).
    batch.execute('''
      CREATE TABLE device_meta (
        meta_key TEXT PRIMARY KEY,
        meta_value TEXT
      )
    ''');

    // App-wide print settings synced from the web's config.json. Each
    // row holds one logical block (branding / invoice_settings /
    // statement_settings) as a JSON blob. The native PDF renderer reads
    // these on every print, so changes on the web propagate to mobile
    // on the next /sync/snapshot pull.
    batch.execute('''
      CREATE TABLE app_settings (
        setting_key TEXT PRIMARY KEY,
        setting_value TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');

    // Customer mirror. `acc_id` is the GL key the server expects on
    // invoice/collection POSTs; `am_id` is the customer's primary key
    // for display/joins.
    batch.execute('''
      CREATE TABLE customers (
        am_id INTEGER PRIMARY KEY,
        acc_id INTEGER NOT NULL,
        am_code INTEGER NOT NULL DEFAULT 0,
        am_name TEXT NOT NULL,
        tel TEXT NOT NULL DEFAULT '',
        balance REAL NOT NULL DEFAULT 0
      )
    ''');
    batch.execute('CREATE INDEX idx_customers_acc_id ON customers(acc_id)');
    batch.execute('CREATE INDEX idx_customers_name ON customers(am_name)');

    // Item mirror. The 4 unit-related ints are passed through to
    // /ops/invoice unchanged — the server's fat_det SP wants them all.
    batch.execute('''
      CREATE TABLE items (
        item_id INTEGER PRIMARY KEY,
        type_id INTEGER NOT NULL,
        unit_id INTEGER NOT NULL,
        unit_data_id INTEGER NOT NULL,
        unit_name TEXT NOT NULL DEFAULT '',
        unit_convert REAL NOT NULL DEFAULT 1,
        item_code TEXT NOT NULL DEFAULT '',
        item_name TEXT NOT NULL,
        price REAL NOT NULL DEFAULT 0
      )
    ''');
    batch.execute('CREATE INDEX idx_items_code ON items(item_code)');
    batch.execute('CREATE INDEX idx_items_name ON items(item_name)');

    // Per-customer default discount (mirrors tafaseel_customer_defaults).
    // discount_mode mirrors the web: 'immediate' applies the per-piece
    // rate at line-creation time on every invoice; 'periodic' skips the
    // line discount, accumulating it for a separate "خصم مسموح به"
    // sanad the operator issues at period close.
    batch.execute('''
      CREATE TABLE customer_defaults (
        am_id INTEGER PRIMARY KEY,
        default_discount_per_piece REAL NOT NULL DEFAULT 0,
        discount_mode TEXT NOT NULL DEFAULT 'immediate'
      )
    ''');

    // Per-customer per-item discount override.
    batch.execute('''
      CREATE TABLE customer_item_discounts (
        am_id INTEGER NOT NULL,
        item_id INTEGER NOT NULL,
        discount_per_piece REAL NOT NULL DEFAULT 0,
        PRIMARY KEY (am_id, item_id)
      )
    ''');

    // Pending operations queue. Every offline write lands here first
    // and is pushed to /api/mobile/v1/ops/<type> by SyncService when
    // the network is available. `op_seq` is the device-wide
    // monotonically-increasing counter that pairs with the device
    // UUID for server-side idempotency — see CLAUDE.md note on the
    // double-post race the previous build hit.
    //
    // Status lifecycle: pending → sent → confirmed (terminal happy)
    //                                   → failed   (terminal sad)
    //                            → pending (network/5xx, retry later)
    batch.execute('''
      CREATE TABLE pending_ops (
        op_id INTEGER PRIMARY KEY AUTOINCREMENT,
        op_seq INTEGER NOT NULL UNIQUE,
        op_type TEXT NOT NULL,
        user_id INTEGER NOT NULL,
        body_json TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        error_text TEXT,
        server_oper_id INTEGER,
        affected_acc_id INTEGER,
        delta_amount REAL NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        attempted_at INTEGER
      )
    ''');
    batch.execute('CREATE INDEX idx_pending_ops_status ON pending_ops(status)');
    batch.execute('CREATE INDEX idx_pending_ops_acc ON pending_ops(affected_acc_id, status)');

    // Cached server-rendered PDFs (Playwright). The user wants offline
    // printing with full server-style fidelity — once we've fetched
    // a PDF online, we keep it locally and replay it offline. Keys
    // look like 'invoice_<oper_id>' or 'statement_<acc>_<from>_<to>'.
    batch.execute('''
      CREATE TABLE cached_pdfs (
        cache_key TEXT PRIMARY KEY,
        pdf_blob BLOB NOT NULL,
        byte_size INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
    batch.execute('CREATE INDEX idx_cached_pdfs_at ON cached_pdfs(created_at)');

    // Cached statement JSON. One row per acc_id (latest fetch wins) —
    // simpler offline UX than range-keyed caches: the user always has
    // *something* to view for each customer they previously opened,
    // even if today's date pickers don't match exactly.
    batch.execute('''
      CREATE TABLE cached_statements (
        acc_id INTEGER PRIMARY KEY,
        date_from INTEGER NOT NULL,
        date_to INTEGER NOT NULL,
        data_json TEXT NOT NULL,
        fetched_at INTEGER NOT NULL
      )
    ''');
    batch.execute('CREATE INDEX idx_cached_statements_at ON cached_statements(fetched_at)');

    // ── invoices + invoice_lines (mirror of myoper_head + myfat_det) ──
    //
    // Patterned after the legacy `api_oper_head` / `api_fat_det` tables
    // the user's earlier mobile setup used. Local table holds every
    // confirmed invoice (pulled by snapshot) PLUS any local-only ones
    // the user just saved offline. The state machine in
    // `is_saved_in_server` is the single source of truth for sync state:
    //
    //   0  = local-only (not pushed yet)
    //   1  = confirmed on server (canonical)
    //   9  = push in flight
    //   88 = push failed (network/5xx) — retryable
    //   99 = push rejected (validation 4xx) — needs user edit/delete
    batch.execute('''
      CREATE TABLE invoices (
        oper_id INTEGER PRIMARY KEY,
        oper_code INTEGER,
        section_type_no INTEGER NOT NULL,
        basic_acc_id INTEGER NOT NULL,
        am_name TEXT,
        int_oper_date INTEGER NOT NULL DEFAULT 0,
        int_oper_due_date INTEGER NOT NULL DEFAULT 0,
        oper_value REAL NOT NULL DEFAULT 0,
        oper_disc_value REAL NOT NULL DEFAULT 0,
        oper_net_value REAL NOT NULL DEFAULT 0,
        notes TEXT,
        created_user_id INTEGER,
        created_user_name TEXT,
        is_saved_in_server INTEGER NOT NULL DEFAULT 1,
        refrence_id TEXT,
        sender_oper_id INTEGER,
        origin_device_uuid TEXT,
        save_eror_mes TEXT,
        cached_at INTEGER NOT NULL,
        modified_at INTEGER
      )
    ''');
    batch.execute('CREATE INDEX idx_invoices_acc ON invoices(basic_acc_id, int_oper_date)');
    batch.execute('CREATE INDEX idx_invoices_state ON invoices(is_saved_in_server)');
    batch.execute('CREATE INDEX idx_invoices_origin ON invoices(origin_device_uuid)');
    batch.execute('CREATE INDEX idx_invoices_date ON invoices(int_oper_date)');

    batch.execute('''
      CREATE TABLE invoice_lines (
        oper_id INTEGER NOT NULL,
        fat_item_no INTEGER NOT NULL,
        item_id INTEGER NOT NULL,
        item_name TEXT,
        item_code TEXT,
        unit_id INTEGER,
        unit_data_id INTEGER,
        unit_name TEXT,
        unit_convert REAL DEFAULT 1,
        fat_qty REAL NOT NULL DEFAULT 0,
        fat_price REAL NOT NULL DEFAULT 0,
        fat_disc_value REAL NOT NULL DEFAULT 0,
        fat_value REAL NOT NULL DEFAULT 0,
        fat_net_value REAL NOT NULL DEFAULT 0,
        PRIMARY KEY (oper_id, fat_item_no)
      )
    ''');
    batch.execute('CREATE INDEX idx_lines_item ON invoice_lines(item_id)');

    // Last sale price per (customer, item) — populated from
    // /sync/snapshot/v2's customer_item_last_prices block. The new-
    // invoice screen reads this when the salesperson picks an item
    // and pre-fills the price field with whatever this customer
    // last paid for it (instead of the catalog default).
    batch.execute('''
      CREATE TABLE customer_item_last_prices (
        acc_id INTEGER NOT NULL,
        item_id INTEGER NOT NULL,
        price REAL NOT NULL,
        date_int INTEGER NOT NULL,
        oper_code INTEGER,
        PRIMARY KEY (acc_id, item_id)
      )
    ''');
    batch.execute(
        'CREATE INDEX idx_last_price_item ON customer_item_last_prices(item_id)');

    await batch.commit(noResult: true);
  }

  Future<void> _onUpgrade(Database db, int from, int to) async {
    if (from < 2) {
      // v1 → v2: cached_pdfs + cached_statements for offline server-PDF
      // replay and offline statement viewing.
      await db.execute('''
        CREATE TABLE IF NOT EXISTS cached_pdfs (
          cache_key TEXT PRIMARY KEY,
          pdf_blob BLOB NOT NULL,
          byte_size INTEGER NOT NULL,
          created_at INTEGER NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_cached_pdfs_at ON cached_pdfs(created_at)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS cached_statements (
          acc_id INTEGER PRIMARY KEY,
          date_from INTEGER NOT NULL,
          date_to INTEGER NOT NULL,
          data_json TEXT NOT NULL,
          fetched_at INTEGER NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_cached_statements_at ON cached_statements(fetched_at)');
    }
    if (from < 3) {
      // v2 → v3: invoices + invoice_lines mirror tables (mob2 pattern).
      await db.execute('''
        CREATE TABLE IF NOT EXISTS invoices (
          oper_id INTEGER PRIMARY KEY,
          oper_code INTEGER,
          section_type_no INTEGER NOT NULL,
          basic_acc_id INTEGER NOT NULL,
          am_name TEXT,
          int_oper_date INTEGER NOT NULL DEFAULT 0,
          int_oper_due_date INTEGER NOT NULL DEFAULT 0,
          oper_value REAL NOT NULL DEFAULT 0,
          oper_disc_value REAL NOT NULL DEFAULT 0,
          oper_net_value REAL NOT NULL DEFAULT 0,
          notes TEXT,
          created_user_id INTEGER,
          created_user_name TEXT,
          is_saved_in_server INTEGER NOT NULL DEFAULT 1,
          refrence_id TEXT,
          sender_oper_id INTEGER,
          origin_device_uuid TEXT,
          save_eror_mes TEXT,
          cached_at INTEGER NOT NULL,
          modified_at INTEGER
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_invoices_acc ON invoices(basic_acc_id, int_oper_date)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_invoices_state ON invoices(is_saved_in_server)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_invoices_origin ON invoices(origin_device_uuid)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_invoices_date ON invoices(int_oper_date)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS invoice_lines (
          oper_id INTEGER NOT NULL,
          fat_item_no INTEGER NOT NULL,
          item_id INTEGER NOT NULL,
          item_name TEXT,
          item_code TEXT,
          unit_id INTEGER,
          unit_data_id INTEGER,
          unit_name TEXT,
          unit_convert REAL DEFAULT 1,
          fat_qty REAL NOT NULL DEFAULT 0,
          fat_price REAL NOT NULL DEFAULT 0,
          fat_disc_value REAL NOT NULL DEFAULT 0,
          fat_value REAL NOT NULL DEFAULT 0,
          fat_net_value REAL NOT NULL DEFAULT 0,
          PRIMARY KEY (oper_id, fat_item_no)
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_lines_item ON invoice_lines(item_id)');
    }
    if (from < 4) {
      // v3 → v4: app_settings (branding + print style synced from web).
      await db.execute('''
        CREATE TABLE IF NOT EXISTS app_settings (
          setting_key TEXT PRIMARY KEY,
          setting_value TEXT NOT NULL,
          updated_at INTEGER NOT NULL
        )
      ''');
    }
    if (from < 5) {
      // v4 → v5: discount_mode column on customer_defaults so the
      // mobile invoice screen can match the web's periodic-vs-immediate
      // discount behaviour. Existing rows default to 'immediate' (the
      // pre-feature behaviour) so legacy customers don't change mode.
      try {
        await db.execute(
          "ALTER TABLE customer_defaults ADD COLUMN discount_mode "
          "TEXT NOT NULL DEFAULT 'immediate'",
        );
      } catch (_) {
        // sqlite throws if the column exists already (e.g. fresh
        // install path went through onCreate). Safe to swallow.
      }
    }
    if (from < 6) {
      // v5 → v6: customer_item_last_prices for "last price for this
      // customer × this item" auto-fill on the invoice screen.
      await db.execute('''
        CREATE TABLE IF NOT EXISTS customer_item_last_prices (
          acc_id INTEGER NOT NULL,
          item_id INTEGER NOT NULL,
          price REAL NOT NULL,
          date_int INTEGER NOT NULL,
          oper_code INTEGER,
          PRIMARY KEY (acc_id, item_id)
        )
      ''');
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_last_price_item '
          'ON customer_item_last_prices(item_id)');
    }
  }

  // ── device_meta helpers ────────────────────────────────────────────

  Future<String?> getMeta(String key) async {
    final rows = await (await db).query(
      'device_meta', columns: ['meta_value'],
      where: 'meta_key = ?', whereArgs: [key], limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['meta_value'] as String?;
  }

  Future<void> setMeta(String key, String value) async {
    await (await db).insert(
      'device_meta', {'meta_key': key, 'meta_value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ── app_settings helpers (server-synced print/branding config) ─────

  /// Fetch a single settings blob (e.g. `'branding'`) as a Map. Returns
  /// an empty map if the key doesn't exist or the JSON is malformed —
  /// callers fall back to in-app defaults.
  Future<Map<String, dynamic>> getSettings(String key) async {
    final rows = await (await db).query(
      'app_settings', columns: ['setting_value'],
      where: 'setting_key = ?', whereArgs: [key], limit: 1,
    );
    if (rows.isEmpty) return const {};
    final raw = rows.first['setting_value'] as String?;
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return const {};
  }

  /// Persist a settings blob. Pass `null` map to delete.
  Future<void> setSettings(String key, Map<String, dynamic>? value) async {
    final db_ = await db;
    if (value == null) {
      await db_.delete('app_settings', where: 'setting_key = ?', whereArgs: [key]);
      return;
    }
    await db_.insert('app_settings', {
      'setting_key':   key,
      'setting_value': jsonEncode(value),
      'updated_at':    DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Reads branding from the synced settings store. NO fallback values
  /// are baked in — when the server hasn't configured a field, we
  /// return an empty string and the renderer simply skips that line.
  /// This avoids printing the wrong company info when the device is
  /// pointed at a different DB than the original Tafaseel install.
  Future<Map<String, dynamic>> getBranding() async {
    final stored = await getSettings('branding');
    String _str(dynamic v) => v == null ? '' : v.toString().trim();
    return {
      'company_name': _str(stored['company_name']),
      'address':      _str(stored['address']),
      'phone':        _str(stored['phone']),
      'fax':          _str(stored['fax']),
      'email':        _str(stored['email']),
      'tax_id':       _str(stored['tax_id']),
    };
  }

  Future<Map<String, dynamic>> getInvoiceSettings() async =>
      getSettings('invoice_settings');

  Future<Map<String, dynamic>> getStatementSettings() async =>
      getSettings('statement_settings');

  /// Sum of fat_qty for a customer's invoices in a date range, broken
  /// down into sales (section_type_no=1) and returns (section_type_no=2).
  /// Used by the statement print path to show "كميّات المبيعات /
  /// كميّات المرتجعات" footer chips that the web's `qty_summary` block
  /// emits but the mobile statement was previously missing.
  Future<Map<String, double>> sumQtyForCustomer({
    required int accId,
    int dateFrom = 0,
    int dateTo = 0,
  }) async {
    final db_ = await db;
    final where = <String>['i.basic_acc_id = ?'];
    final args  = <Object?>[accId];
    if (dateFrom > 0) { where.add('i.int_oper_date >= ?'); args.add(dateFrom); }
    if (dateTo   > 0) { where.add('i.int_oper_date <= ?'); args.add(dateTo); }
    final whereSql = where.join(' AND ');
    final rows = await db_.rawQuery('''
      SELECT i.section_type_no AS sec, SUM(l.fat_qty) AS qty
        FROM invoices i
        INNER JOIN invoice_lines l ON l.oper_id = i.oper_id
       WHERE $whereSql
       GROUP BY i.section_type_no
    ''', args);
    var sales = 0.0, returns = 0.0;
    for (final r in rows) {
      final sec = (r['sec'] as int?) ?? 0;
      final qty = (r['qty'] as num?)?.toDouble() ?? 0;
      if (sec == 1) sales = qty;
      else if (sec == 2) returns = qty;
    }
    return {'sales_qty': sales, 'returns_qty': returns};
  }

  // ── users helpers ──────────────────────────────────────────────────

  Future<List<Map<String, Object?>>> listUsers() async {
    return (await db).query('users', orderBy: 'last_active_at DESC');
  }

  Future<Map<String, Object?>?> activeUser() async {
    final rows = await (await db).query(
      'users', where: 'is_active = 1', limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> upsertUser({
    required int userId,
    required String username,
    String? displayName,
    required String token,
    int branchId = 0,
    int compId = 0,
    bool makeActive = true,
  }) async {
    final dbi = await db;
    await dbi.transaction((txn) async {
      if (makeActive) {
        await txn.update('users', {'is_active': 0});
      }
      await txn.insert('users', {
        'user_id': userId,
        'username': username,
        'display_name': displayName,
        'token': token,
        'branch_id': branchId,
        'comp_id': compId,
        'last_active_at': DateTime.now().millisecondsSinceEpoch,
        'is_active': makeActive ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> setActiveUser(int userId) async {
    final dbi = await db;
    await dbi.transaction((txn) async {
      await txn.update('users', {'is_active': 0});
      await txn.update(
        'users',
        {
          'is_active': 1,
          'last_active_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'user_id = ?',
        whereArgs: [userId],
      );
    });
  }

  Future<void> removeUser(int userId) async {
    await (await db).delete(
      'users', where: 'user_id = ?', whereArgs: [userId],
    );
  }

  // ── snapshot UPSERT helpers ────────────────────────────────────────

  Future<void> upsertCustomers(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return;
    final dbi = await db;
    final batch = dbi.batch();
    for (final r in rows) {
      batch.insert('customers', {
        'am_id': r['am_id'],
        'acc_id': r['acc_id'],
        'am_code': r['am_code'] ?? 0,
        'am_name': r['am_name'],
        'tel': r['tel'] ?? '',
        'balance': (r['balance'] as num?)?.toDouble() ?? 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<void> upsertItems(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return;
    final dbi = await db;
    final batch = dbi.batch();
    for (final r in rows) {
      batch.insert('items', {
        'item_id': r['item_id'],
        'type_id': r['type_id'],
        'unit_id': r['unit_id'],
        'unit_data_id': r['unit_data_id'],
        'unit_name': r['unit_name'] ?? '',
        'unit_convert': (r['unit_convert'] as num?)?.toDouble() ?? 1,
        'item_code': r['item_code'] ?? '',
        'item_name': r['item_name'],
        'price': (r['price'] as num?)?.toDouble() ?? 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<void> upsertDefaults(List<Map<String, dynamic>> rows) async {
    final dbi = await db;
    final batch = dbi.batch();
    // Snapshot is authoritative — anything not in the snapshot is
    // assumed cleared on the server. Wipe + reinsert.
    batch.delete('customer_defaults');
    for (final r in rows) {
      final mode = (r['discount_mode'] as String?)?.trim();
      batch.insert('customer_defaults', {
        'am_id': r['am_id'],
        'default_discount_per_piece':
            (r['default_discount_per_piece'] as num?)?.toDouble() ?? 0,
        'discount_mode': (mode == 'periodic') ? 'periodic' : 'immediate',
      });
    }
    await batch.commit(noResult: true);
  }

  /// Optimistic local patch of the customers row — used by the
  /// customer-edit screen so the UI reflects the change without
  /// waiting for the push round-trip. The next snapshot pull will
  /// overwrite anything anyway, so we trust the operator's input.
  Future<void> patchCustomerLocal({
    required int amId,
    required String name,
    String? tel,
  }) async {
    final dbi = await db;
    await dbi.update(
      'customers',
      {'am_name': name, if (tel != null) 'tel': tel},
      where: 'am_id = ?', whereArgs: [amId],
    );
  }

  /// Insert-or-update a customer's default-discount row locally.
  /// rate<=0 with periodic mode is allowed — represents "no per-piece
  /// rate yet but the operator wants the next sale to skip the
  /// auto-discount" semantics.
  Future<void> upsertCustomerDefaultLocal({
    required int amId,
    required double rate,
    required String mode,
  }) async {
    final dbi = await db;
    final m = (mode == 'periodic') ? 'periodic' : 'immediate';
    // INSERT OR REPLACE handles both new and existing rows. We don't
    // delete the row when rate<=0 because the mode field still carries
    // information ('periodic' alone is meaningful even with rate=0).
    await dbi.execute(
      'INSERT OR REPLACE INTO customer_defaults '
      '(am_id, default_discount_per_piece, discount_mode) '
      'VALUES (?, ?, ?)',
      [amId, rate, m],
    );
  }

  /// Returns the per-piece discount AND mode for an am_id, or null when
  /// the customer has no defaults row. The invoice screen uses both to
  /// decide whether to apply the discount on the line (immediate) or
  /// skip it (periodic — the operator will issue a sanad later).
  Future<({double rate, String mode})?> getCustomerDiscount(int amId) async {
    final rows = await (await db).query(
      'customer_defaults',
      columns: ['default_discount_per_piece', 'discount_mode'],
      where: 'am_id = ?', whereArgs: [amId], limit: 1,
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    return (
      rate: (r['default_discount_per_piece'] as num?)?.toDouble() ?? 0,
      mode: (r['discount_mode'] as String?) ?? 'immediate',
    );
  }

  Future<void> upsertItemDiscounts(List<Map<String, dynamic>> rows) async {
    final dbi = await db;
    final batch = dbi.batch();
    batch.delete('customer_item_discounts');
    for (final r in rows) {
      batch.insert('customer_item_discounts', {
        'am_id': r['am_id'],
        'item_id': r['item_id'],
        'discount_per_piece':
            (r['discount_per_piece'] as num?)?.toDouble() ?? 0,
      });
    }
    await batch.commit(noResult: true);
  }

  /// Upsert last-sale prices. `replaceAll: true` clears the table first
  /// (used on first-sync / db_changed where the server ships every pair).
  /// `replaceAll: false` does row-by-row REPLACE so unchanged pairs
  /// keep their cached entries (used on delta sync where the server
  /// only ships pairs whose backing invoice changed).
  Future<void> upsertCustomerItemLastPrices(
      List<Map<String, dynamic>> rows,
      {bool replaceAll = false}) async {
    final dbi = await db;
    final batch = dbi.batch();
    if (replaceAll) batch.delete('customer_item_last_prices');
    for (final r in rows) {
      batch.insert(
        'customer_item_last_prices',
        {
          'acc_id':    (r['acc_id']   as num?)?.toInt() ?? 0,
          'item_id':   (r['item_id']  as num?)?.toInt() ?? 0,
          'price':     (r['price']    as num?)?.toDouble() ?? 0,
          'date_int':  (r['date_int'] as num?)?.toInt() ?? 0,
          'oper_code': (r['oper_code'] as num?)?.toInt() ?? 0,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  /// Returns the last price + date this customer paid for this item,
  /// or null if there's no cached pair (the customer never bought this
  /// item, or the invoice was created on another device that hasn't
  /// synced yet). Caller falls back to the catalog price.
  Future<Map<String, Object?>?> lastPriceFor(int accId, int itemId) async {
    final dbi = await db;
    final rows = await dbi.query(
      'customer_item_last_prices',
      columns: ['price', 'date_int', 'oper_code'],
      where: 'acc_id = ? AND item_id = ?',
      whereArgs: [accId, itemId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first;
  }

  // ── read helpers for screens ───────────────────────────────────────

  Future<List<Map<String, Object?>>> searchCustomers(String q,
      {String filter = 'all'}) async {
    // Filter applies to the SERVER balance only — pending deltas live
    // outside the customers table and the home screen merges them in
    // when rendering. That's deliberate: filtering by post-merge balance
    // in SQL would require a join that doesn't pay for itself when the
    // device usually has 0-5 pending ops at a time.
    // Default ('all') hides zero-balance customers — they're not
    // actionable and pad the list with noise. The 'settled' chip is
    // there for the rare case where someone wants to verify a paid-up
    // customer is in the mirror.
    final filterClause = switch (filter) {
      'owed'    => 'balance > 0',
      'credit'  => 'balance < 0',
      'settled' => 'balance = 0',
      _         => 'balance <> 0',
    };
    final whereParts = <String>[];
    final whereArgs  = <Object?>[];
    if (q.isNotEmpty) {
      whereParts.add('(am_name LIKE ? OR tel LIKE ? OR CAST(am_code AS TEXT) LIKE ?)');
      whereArgs.addAll(['%$q%', '%$q%', '$q%']);
    }
    if (filterClause != null) whereParts.add(filterClause);
    final whereStr = whereParts.isEmpty ? null : whereParts.join(' AND ');
    return (await db).query(
      'customers',
      where: whereStr, whereArgs: whereStr == null ? null : whereArgs,
      orderBy: 'am_name',
      limit: 500,
    );
  }

  /// Aggregate totals across the FULL customers mirror — used by the
  /// home screen's stats strip. We deliberately ignore pending-ops
  /// deltas here: the strip reflects what's on the server right now,
  /// and the per-customer card already shows pending overlays.
  Future<({double owedTotal, double creditTotal,
          int owedCount, int creditCount, int settledCount})>
      customerTotals() async {
    final rows = await (await db).rawQuery('''
      SELECT
        COALESCE(SUM(CASE WHEN balance > 0 THEN balance     ELSE 0 END), 0) AS owed_total,
        COALESCE(SUM(CASE WHEN balance < 0 THEN -balance    ELSE 0 END), 0) AS credit_total,
        SUM(CASE WHEN balance > 0 THEN 1 ELSE 0 END) AS owed_n,
        SUM(CASE WHEN balance < 0 THEN 1 ELSE 0 END) AS credit_n,
        SUM(CASE WHEN balance = 0 THEN 1 ELSE 0 END) AS settled_n
        FROM customers
    ''');
    final r = rows.first;
    return (
      owedTotal:    (r['owed_total']   as num?)?.toDouble() ?? 0,
      creditTotal:  (r['credit_total'] as num?)?.toDouble() ?? 0,
      owedCount:    (r['owed_n']       as int?) ?? 0,
      creditCount:  (r['credit_n']     as int?) ?? 0,
      settledCount: (r['settled_n']    as int?) ?? 0,
    );
  }

  Future<int> customerCount() async {
    final rows = await (await db).rawQuery('SELECT COUNT(*) AS n FROM customers');
    return (rows.first['n'] as int?) ?? 0;
  }

  /// One-line diagnostic snapshot — surfaced in the home AppBar so we
  /// can see at a glance what's actually cached on this device,
  /// without needing adb access.
  Future<({int customers, int items, int statements,
          int pending, int invoices, int invoice_lines})>
      diagCounts() async {
    final dbi = await db;
    Future<int> _q(String table) async {
      final r = await dbi.rawQuery('SELECT COUNT(*) AS n FROM $table');
      return (r.first['n'] as int?) ?? 0;
    }
    return (
      customers: await _q('customers'),
      items:     await _q('items'),
      statements: await _q('cached_statements'),
      invoices: await _q('invoices'),
      invoice_lines: await _q('invoice_lines'),
      pending:   await _q('pending_ops'),
    );
  }

  /// All known customers, used by the first-login "prepare offline"
  /// task to enumerate which statements to pre-fetch.
  Future<List<Map<String, Object?>>> allCustomers() async {
    return (await db).query(
      'customers',
      columns: ['acc_id', 'am_id', 'am_name'],
      orderBy: 'am_name',
    );
  }

  Future<int> itemCount() async {
    final rows = await (await db).rawQuery('SELECT COUNT(*) AS n FROM items');
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Items list for the items screen. Filters by name/code (LIKE),
  /// optionally filters by price-presence, and accepts a sort spec.
  ///
  /// `filter`:  'all' | 'priced' | 'unpriced'
  /// `sort`:    'name_asc' | 'name_desc' | 'price_asc' | 'price_desc'
  ///            | 'code_asc'
  Future<List<Map<String, Object?>>> searchItems(String q,
      {String filter = 'all', String sort = 'name_asc'}) async {
    final whereParts = <String>[];
    final whereArgs = <Object?>[];
    if (q.isNotEmpty) {
      whereParts.add('(item_name LIKE ? OR item_code LIKE ?)');
      whereArgs.addAll(['%$q%', '%$q%']);
    }
    final filterClause = switch (filter) {
      'priced'   => 'price > 0',
      'unpriced' => 'price = 0',
      _          => null,
    };
    if (filterClause != null) whereParts.add(filterClause);
    final orderBy = switch (sort) {
      'name_desc'  => 'item_name DESC',
      'price_asc'  => 'price ASC, item_name ASC',
      'price_desc' => 'price DESC, item_name ASC',
      'code_asc'   => 'CAST(item_code AS INTEGER) ASC, item_code ASC',
      _            => 'item_name ASC',
    };
    return (await db).query(
      'items',
      where: whereParts.isEmpty ? null : whereParts.join(' AND '),
      whereArgs: whereParts.isEmpty ? null : whereArgs,
      orderBy: orderBy,
      limit: 500,
    );
  }

  /// Aggregate stats over the FULL items mirror — drives the items
  /// screen's hero strip. Independent of the active search/filter
  /// so the strip always reflects the whole catalogue.
  Future<({int total, int priced, int unpriced,
          double avgPrice, double maxPrice, double minPrice})>
      itemStats() async {
    final rows = await (await db).rawQuery('''
      SELECT
        COUNT(*) AS total,
        SUM(CASE WHEN price > 0 THEN 1 ELSE 0 END) AS priced,
        SUM(CASE WHEN price = 0 THEN 1 ELSE 0 END) AS unpriced,
        AVG(CASE WHEN price > 0 THEN price END) AS avg_p,
        MAX(price) AS max_p,
        MIN(CASE WHEN price > 0 THEN price END) AS min_p
        FROM items
    ''');
    final r = rows.first;
    return (
      total:    (r['total']    as int?) ?? 0,
      priced:   (r['priced']   as int?) ?? 0,
      unpriced: (r['unpriced'] as int?) ?? 0,
      avgPrice: (r['avg_p']    as num?)?.toDouble() ?? 0,
      maxPrice: (r['max_p']    as num?)?.toDouble() ?? 0,
      minPrice: (r['min_p']    as num?)?.toDouble() ?? 0,
    );
  }

  Future<Map<String, Object?>?> customerByAccId(int accId) async {
    final rows = await (await db).query(
      'customers', where: 'acc_id = ?', whereArgs: [accId], limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  // ── pending_ops helpers ────────────────────────────────────────────

  /// Atomic next-op_seq. Reads MAX(op_seq) and adds 1 inside a
  /// transaction; the UNIQUE constraint on op_seq is the safety net if
  /// two writes ever race here. Counter is device-wide (not per user),
  /// matching the server-side composite PK (device_uuid, op_seq).
  Future<int> nextOpSeq() async {
    final dbi = await db;
    return await dbi.transaction<int>((txn) async {
      final rows = await txn.rawQuery(
          'SELECT IFNULL(MAX(op_seq), 0) AS m FROM pending_ops');
      return ((rows.first['m'] as int?) ?? 0) + 1;
    });
  }

  /// Insert a pending op. Returns the new op_id.
  /// `delta_amount` + `affected_acc_id` are denormalized so the home
  /// screen's overlay query stays cheap (no JSON parsing per row).
  Future<int> insertPendingOp({
    required int opSeq,
    required String opType,
    required int userId,
    required Map<String, dynamic> body,
    required int affectedAccId,
    required double delta,
  }) async {
    return (await db).insert('pending_ops', {
      'op_seq': opSeq,
      'op_type': opType,
      'user_id': userId,
      'body_json': jsonEncode(body),
      'status': 'pending',
      'affected_acc_id': affectedAccId,
      'delta_amount': delta,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// Returns ops needing transmission: status pending OR failed (failed
  /// rows are network-error orphans the previous push retry-loop should
  /// re-attempt; non-retryable errors stay 'failed' but already cached
  /// the server's response so re-push is idempotent anyway).
  Future<List<Map<String, Object?>>> listPushable() async {
    // Anything that isn't confirmed yet is "in flight" from the user's
    // perspective. 'sent' rows can stick around when push starts then
    // hits a network drop; we still want them surfaced in the
    // statement overlay so the user sees their freshly-saved op
    // until it confirms (or eventually flips to failed).
    return (await db).query(
      'pending_ops',
      where: "status != 'confirmed'",
      orderBy: 'op_seq',
    );
  }

  Future<List<Map<String, Object?>>> listAllPending() async {
    return (await db).query(
      'pending_ops',
      where: "status != 'confirmed'",
      orderBy: 'op_seq DESC',
    );
  }

  Future<int> countPushable() async {
    final rows = await (await db).rawQuery(
        "SELECT COUNT(*) AS n FROM pending_ops WHERE status IN ('pending', 'failed')");
    return (rows.first['n'] as int?) ?? 0;
  }

  Future<void> markSent(int opId) async {
    await (await db).update(
      'pending_ops',
      {
        'status': 'sent',
        'attempted_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'op_id = ?', whereArgs: [opId],
    );
  }

  Future<void> markConfirmed(int opId, int? serverOperId) async {
    await (await db).update(
      'pending_ops',
      {'status': 'confirmed', 'server_oper_id': serverOperId, 'error_text': null},
      where: 'op_id = ?', whereArgs: [opId],
    );
  }

  /// `retryable=false` means the server rejected on validation grounds
  /// (4xx) — the client must edit or discard before another attempt.
  /// `retryable=true` flips the row back to pending so the next sync
  /// cycle re-pushes (network/5xx).
  Future<void> markFailed(int opId, String error, {required bool retryable}) async {
    await (await db).update(
      'pending_ops',
      {
        'status': retryable ? 'pending' : 'failed',
        'error_text': error,
        'attempted_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'op_id = ?', whereArgs: [opId],
    );
  }

  Future<void> deletePendingOp(int opId) async {
    await (await db).delete('pending_ops', where: 'op_id = ?', whereArgs: [opId]);
  }

  /// Delta map: acc_id → Σ pending deltas (positive = customer owes
  /// more, negative = customer paid). Used by the home/customer-detail
  /// screens so balances reflect just-saved offline ops.
  ///
  /// Confirmed rows are excluded — once the server has the row, the
  /// next snapshot will already include the new balance, so adding the
  /// delta would double-count.
  Future<Map<int, double>> pendingDeltas() async {
    final rows = await (await db).rawQuery('''
      SELECT affected_acc_id AS acc, SUM(delta_amount) AS d
        FROM pending_ops
       WHERE affected_acc_id IS NOT NULL
         AND status != 'confirmed'
       GROUP BY affected_acc_id
    ''');
    final out = <int, double>{};
    for (final r in rows) {
      final acc = r['acc'] as int?;
      if (acc == null) continue;
      out[acc] = (r['d'] as num?)?.toDouble() ?? 0;
    }
    return out;
  }

  /// Most recent confirmed op_seq → server_oper_id for a given device.
  /// Helpful at startup for /ops/status reconciliation in Phase 4.
  // ── PDF cache (deprecated) ───────────────────────────────────────
  //
  // All PDF + invoice-data caching is gone. The `invoices` +
  // `invoice_lines` mirror tables now hold every record the print
  // path needs, and `PdfNativeBridge` (Kotlin) generates the PDF
  // on-demand. The `cached_pdfs` table itself is left in the schema
  // for backwards compatibility on already-installed devices —
  // future installs won't hit it, and the diag dialog no longer
  // surfaces the count.

  // ── Statement JSON cache ────────────────────────────────────────

  /// Total cached_statements rows — exposed to the UI so the user can
  /// see at a glance whether the offline cache actually populated.
  Future<int> cachedStatementsCount() async {
    final rows = await (await db).rawQuery(
        'SELECT COUNT(*) AS n FROM cached_statements');
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Total movements across every cached statement. Useful in the
  /// home-screen diagnostic chip — distinguishes "cached but empty"
  /// from "cached and populated".
  Future<int> cachedMovementsTotal() async {
    final dbi = await db;
    final rows = await dbi.query('cached_statements',
        columns: ['data_json']);
    var total = 0;
    for (final r in rows) {
      try {
        final m = jsonDecode(r['data_json'] as String) as Map<String, dynamic>;
        total += ((m['movements'] as List?) ?? const []).length;
      } catch (_) {/* skip malformed row */}
    }
    return total;
  }

  /// Bulk-cache statements coming from /sync/snapshot — one row per
  /// account, all written in a single transaction. Existing rows for
  /// the same accounts are replaced; rows for unrelated accounts are
  /// preserved so partial syncs don't wipe usable data.
  /// Wipe all mirror tables — used when the server signals
  /// `db_changed: true`, meaning the operator switched the source DB
  /// and the local cache references acc_ids / oper_ids that no longer
  /// exist. Customers/items are NOT wiped here because the snapshot
  /// in the SAME response replaces them in full; touching them would
  /// just create a brief empty-list flash on the home screen.
  Future<void> wipeMirrors() async {
    final dbi = await db;
    await dbi.transaction((txn) async {
      await txn.delete('cached_statements');
      await txn.delete('invoices');
      await txn.delete('invoice_lines');
      // Last-prices map references acc_ids that won't exist after a
      // DB switch — drop it so the next snapshot rebuilds the table
      // from scratch with the new DB's pairs.
      await txn.delete('customer_item_last_prices');
    });
    dev.log('[db] wipeMirrors: cached_statements + invoices + '
            'invoice_lines + last_prices cleared (db_changed signal)',
        name: 'tafaseel');
  }

  /// Insert/replace cached statements for a SINGLE batch of accounts —
  /// the customers-bulk pagination path. Distinct from
  /// `bulkCacheStatements` which processes the entire snapshot at
  /// once: this version only touches the rows in `byAccId`, leaving
  /// other accounts' caches untouched. Caller is expected to invoke
  /// this once per /sync/customers-bulk response (50 accs per call).
  Future<void> mergeBatchStatements(
      Map<String, dynamic> byAccId,
      {required int from, required int to}) async {
    if (byAccId.isEmpty) return;
    final dbi = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final batch = dbi.batch();
    for (final entry in byAccId.entries) {
      final accId = int.tryParse(entry.key);
      if (accId == null) continue;
      final data = entry.value;
      if (data is! Map) continue;
      final mapped = Map<String, dynamic>.from(data as Map);
      batch.delete('cached_statements',
          where: 'acc_id = ?', whereArgs: [accId]);
      batch.insert('cached_statements', {
        'acc_id':     accId,
        'date_from':  from,
        'date_to':    to,
        'data_json':  jsonEncode(mapped),
        'fetched_at': now,
      });
    }
    await batch.commit(noResult: true);
  }

  Future<void> bulkCacheStatements(
      Map<String, dynamic> byAccId,
      {required int from, required int to}) async {
    if (byAccId.isEmpty) {
      dev.log('[db] bulkCache: empty input', name: 'tafaseel');
      return;
    }
    final dbi = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    var saved = 0, skipped = 0;
    final sw = Stopwatch()..start();

    // Pre-validate + JSON-encode OUTSIDE the transaction. JSON encoding
    // is the heaviest per-row work and doesn't need to hold the write
    // lock — keeping it out shrinks the transaction window dramatically.
    final prepared = <Map<String, Object?>>[];
    for (final entry in byAccId.entries) {
      final accId = int.tryParse(entry.key);
      if (accId == null) { skipped++; continue; }
      final data = entry.value;
      if (data is! Map) { skipped++; continue; }
      final mapped = Map<String, dynamic>.from(data as Map);
      prepared.add({
        'acc_id':     accId,
        'date_from':  from,
        'date_to':    to,
        'data_json':  jsonEncode(mapped),
        'fetched_at': now,
      });
    }
    final encodeMs = sw.elapsedMilliseconds;

    // Single batch — sqflite batches all the deletes + inserts into one
    // round-trip to the platform side, which removed ~5x overhead vs.
    // the previous per-row await pattern. `noResult: true` skips the
    // result-list allocation we don't need.
    final batch = dbi.batch();
    for (final row in prepared) {
      batch.delete('cached_statements',
          where: 'acc_id = ?', whereArgs: [row['acc_id']]);
      batch.insert('cached_statements', row);
      saved++;
    }
    await batch.commit(noResult: true);

    dev.log('[db] bulkCache: saved=$saved skipped=$skipped '
            'encode=${encodeMs}ms total=${sw.elapsedMilliseconds}ms',
        name: 'tafaseel');
  }

  /// Stores (or overwrites) the LAST-FETCHED statement for an account.
  /// We deliberately keep one row per account regardless of the date
  /// range — when the user is offline they get *some* statement to
  /// look at instead of an empty screen, even if the range they're
  /// asking for differs from what was cached. The UI surfaces the
  /// cached range in the staleness banner.
  Future<void> cacheStatement(
      int accId, int from, int to, Map<String, dynamic> data) async {
    final dbi = await db;
    // Wipe any prior rows for this account so getCachedStatement always
    // returns the most recent fetch regardless of range.
    await dbi.delete('cached_statements',
        where: 'acc_id = ?', whereArgs: [accId]);
    await dbi.insert('cached_statements', {
      'acc_id':     accId,
      'date_from':  from,
      'date_to':    to,
      'data_json':  jsonEncode(data),
      'fetched_at': DateTime.now().millisecondsSinceEpoch,
    });
    // Cap total cached customers at 200; oldest first.
    final rows = await dbi.rawQuery(
        'SELECT COUNT(*) AS n FROM cached_statements');
    final n = (rows.first['n'] as int?) ?? 0;
    if (n > 200) {
      await dbi.execute('''
        DELETE FROM cached_statements WHERE rowid IN (
          SELECT rowid FROM cached_statements ORDER BY fetched_at ASC LIMIT ?
        )
      ''', [n - 200]);
    }
  }

  /// Returns whatever statement was last cached for this account, plus
  /// its original range. The caller decides whether the cached range
  /// is "close enough" to what the user requested.
  Future<({Map<String, dynamic> data, DateTime fetchedAt,
           int from, int to})?>
      getCachedStatement(int accId, [int? from, int? to]) async {
    final dbi = await db;
    final rows = await dbi.query(
      'cached_statements',
      where: 'acc_id = ?', whereArgs: [accId],
      orderBy: 'fetched_at DESC', limit: 1,
    );
    if (rows.isEmpty) return null;
    try {
      final data = jsonDecode(rows.first['data_json'] as String)
          as Map<String, dynamic>;
      final at = DateTime.fromMillisecondsSinceEpoch(
          rows.first['fetched_at'] as int);
      return (
        data: data,
        fetchedAt: at,
        from: rows.first['date_from'] as int,
        to:   rows.first['date_to']   as int,
      );
    } catch (_) {
      return null;
    }
  }

  Future<int> maxConfirmedOpSeq() async {
    final rows = await (await db).rawQuery('''
      SELECT IFNULL(MAX(op_seq), 0) AS m
        FROM pending_ops WHERE status = 'confirmed'
    ''');
    return (rows.first['m'] as int?) ?? 0;
  }

  // ── Local-only customer ids (offline customer creation) ─────────────

  /// Returns the next negative am_id for an offline-created customer.
  /// Negative ids never collide with the server's IDENTITY (always
  /// positive) so a freshly-typed customer can be referenced by
  /// downstream invoices/collections immediately. On confirmation the
  /// SyncService swaps the negative ids for the real positive ones via
  /// `replaceCustomerIds`.
  Future<int> nextLocalAmId() async {
    final dbi = await db;
    final rows = await dbi.rawQuery(
        'SELECT IFNULL(MIN(am_id), 0) AS m FROM customers WHERE am_id < 0');
    final min = (rows.first['m'] as int?) ?? 0;
    return min - 1;  // -1, -2, -3 ...
  }

  /// Insert a placeholder customer row from an offline create. The
  /// `am_code` is left 0 so the home-list chip shows "0" until the
  /// server assigns a real one (cheap signal that this row hasn't
  /// synced yet).
  Future<void> insertLocalCustomer({
    required int amId,
    required int accId,
    required String amName,
    String tel = '',
  }) async {
    await (await db).insert('customers', {
      'am_id': amId,
      'acc_id': accId,
      'am_code': 0,
      'am_name': amName,
      'tel': tel,
      'balance': 0,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// After the server confirms a customer create, swap the temporary
  /// (am_id, acc_id) for the real ones everywhere they're referenced:
  ///   - customers row gets the new ids (DELETE old + INSERT new)
  ///   - pending_ops.affected_acc_id rewritten so subsequent push'es
  ///     against the same customer carry the canonical acc_id
  Future<void> replaceCustomerIds({
    required int oldAmId, required int oldAccId,
    required int newAmId, required int newAccId,
  }) async {
    final dbi = await db;
    await dbi.transaction((txn) async {
      // Read old row, write new row, delete old.
      final rows = await txn.query('customers',
          where: 'am_id = ?', whereArgs: [oldAmId], limit: 1);
      if (rows.isEmpty) return;
      final r = rows.first;
      await txn.delete('customers', where: 'am_id = ?', whereArgs: [oldAmId]);
      await txn.insert('customers', {
        'am_id': newAmId,
        'acc_id': newAccId,
        'am_code': r['am_code'] ?? 0,
        'am_name': r['am_name'],
        'tel': r['tel'] ?? '',
        'balance': r['balance'] ?? 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      // Re-target any pending ops that referenced the temp acc_id.
      await txn.update('pending_ops',
          {'affected_acc_id': newAccId},
          where: 'affected_acc_id = ?', whereArgs: [oldAccId]);
    });
  }

  // ── Invoices + invoice_lines (mob2 mirror) ───────────────────────

  /// Bulk upsert invoice headers from a snapshot pull. Server-pulled
  /// rows always carry `is_saved_in_server = 1`. Uses REPLACE so a
  /// row that was previously local-only (state 0) becomes the
  /// canonical confirmed copy after first server roundtrip.
  Future<void> upsertInvoices(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return;
    final dbi = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final batch = dbi.batch();
    for (final r in rows) {
      batch.insert('invoices', {
        'oper_id':            r['oper_id'],
        'oper_code':          r['oper_code'],
        'section_type_no':    r['section_type_no'] ?? 1,
        'basic_acc_id':       r['basic_acc_id'] ?? 0,
        'am_name':            r['am_name'],
        'int_oper_date':      r['int_oper_date'] ?? 0,
        'int_oper_due_date':  r['int_oper_due_date'] ?? 0,
        'oper_value':         (r['oper_value'] as num?)?.toDouble() ?? 0,
        'oper_disc_value':    (r['oper_disc_value'] as num?)?.toDouble() ?? 0,
        'oper_net_value':     (r['oper_net_value'] as num?)?.toDouble() ?? 0,
        'notes':              r['notes'],
        'created_user_id':    r['created_user_id'],
        'created_user_name':  r['created_user_name'],
        'is_saved_in_server': r['is_saved_in_server'] ?? 1,
        'refrence_id':        r['refrence_id'],
        'sender_oper_id':     r['sender_oper_id'],
        'origin_device_uuid': r['origin_device_uuid'],
        'save_eror_mes':      r['save_eror_mes'],
        'cached_at':          now,
        'modified_at':        now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  /// Bulk upsert invoice line items. Wipes any pre-existing rows for
  /// each oper_id touched, then inserts the new set — invoice lines
  /// are immutable on the server so we don't need diff logic.
  Future<void> upsertInvoiceLines(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return;
    final dbi = await db;
    // Distinct oper_ids only need ONE delete each. Previously we issued
    // a delete per group iteration plus an insert per line; for an
    // invoice with 50 lines that was 51 awaits. The batch path issues
    // both as a single platform round-trip.
    final operIds = <int>{};
    for (final r in rows) {
      final id = r['oper_id'] as int?;
      if (id != null) operIds.add(id);
    }
    final sw = Stopwatch()..start();
    final batch = dbi.batch();
    // Wipe pre-existing lines per oper_id (server is the source of
    // truth for line content; we don't keep any local edits here).
    for (final id in operIds) {
      batch.delete('invoice_lines',
          where: 'oper_id = ?', whereArgs: [id]);
    }
    for (final l in rows) {
      final id = l['oper_id'] as int?;
      if (id == null) continue;
      batch.insert('invoice_lines', {
        'oper_id':       id,
        'fat_item_no':   l['fat_item_no'] ?? 1,
        'item_id':       l['item_id'] ?? 0,
        'item_name':     l['item_name'],
        'item_code':     l['item_code'],
        'unit_id':       l['unit_id'],
        'unit_data_id':  l['unit_data_id'],
        'unit_name':     l['unit_name'],
        'unit_convert':  (l['unit_convert'] as num?)?.toDouble() ?? 1,
        'fat_qty':       (l['fat_qty']    as num?)?.toDouble() ?? 0,
        'fat_price':     (l['fat_price']  as num?)?.toDouble() ?? 0,
        'fat_disc_value':(l['fat_disc_value'] as num?)?.toDouble() ?? 0,
        'fat_value':     (l['fat_value']  as num?)?.toDouble() ?? 0,
        'fat_net_value': (l['fat_net_value'] as num?)?.toDouble() ?? 0,
      },
      // REPLACE so duplicate (oper_id, fat_item_no) pairs in the
      // server payload don't UNIQUE-collide with each other within
      // the same batch. Seen in the wild on production-sized data
      // where myfat_det may temporarily have parallel rows for the
      // same fat_item_no. Keeping the LAST one matches the snapshot
      // ordering ("most recent first").
      conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
    dev.log('[db] upsertInvoiceLines: ${operIds.length} opers, '
            '${rows.length} lines in ${sw.elapsedMilliseconds}ms',
        name: 'tafaseel');
  }

  /// One-row read by primary key — used by the print path to render
  /// from local data without a server roundtrip.
  Future<Map<String, Object?>?> getInvoice(int operId) async {
    final rows = await (await db).query(
      'invoices', where: 'oper_id = ?', whereArgs: [operId], limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<List<Map<String, Object?>>> getInvoiceLines(int operId) async {
    return (await db).query(
      'invoice_lines',
      where: 'oper_id = ?', whereArgs: [operId],
      orderBy: 'fat_item_no',
    );
  }

  /// List invoices with optional filters.
  ///
  /// `originDeviceUuid`:
  ///   • null  → no filter (show all)
  ///   • ''    → only server-origin (origin_device_uuid IS NULL)
  ///   • '<uuid>' → only this device (or any specific UUID)
  ///
  /// `dateFrom` / `dateTo` are int YYYYMMDD bounds (0 = unbounded).
  Future<List<Map<String, Object?>>> listInvoices({
    String? originDeviceUuid,
    String? notOriginDeviceUuid,
    int dateFrom = 0,
    int dateTo = 0,
    int? sectionTypeNo,
    String? searchQuery,
    int limit = 500,
  }) async {
    final where = <String>[];
    final args = <Object?>[];
    if (originDeviceUuid == '') {
      where.add('origin_device_uuid IS NULL');
    } else if (originDeviceUuid != null) {
      where.add('origin_device_uuid = ?');
      args.add(originDeviceUuid);
    }
    if (notOriginDeviceUuid != null) {
      where.add('(origin_device_uuid IS NULL '
                'OR origin_device_uuid != ?)');
      args.add(notOriginDeviceUuid);
    }
    if (dateFrom > 0) { where.add('int_oper_date >= ?'); args.add(dateFrom); }
    if (dateTo   > 0) { where.add('int_oper_date <= ?'); args.add(dateTo); }
    if (sectionTypeNo != null) {
      where.add('section_type_no = ?'); args.add(sectionTypeNo);
    }
    if (searchQuery != null && searchQuery.isNotEmpty) {
      where.add('(am_name LIKE ? OR CAST(oper_code AS TEXT) LIKE ?)');
      args.add('%$searchQuery%');
      args.add('$searchQuery%');
    }
    return (await db).query(
      'invoices',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'int_oper_date DESC, oper_id DESC',
      limit: limit,
    );
  }

  /// Diagnostic count surfaced in the home-screen status strip.
  Future<int> invoiceCount() async {
    final rows = await (await db).rawQuery(
        'SELECT COUNT(*) AS n FROM invoices');
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Invoices that aren't on the server yet (state 0/9/88/99).
  /// Used by the future "failed-ops" screen + the diag dialog.
  Future<List<Map<String, Object?>>> listUnconfirmedInvoices() async {
    return (await db).query(
      'invoices',
      where: 'is_saved_in_server != 1',
      orderBy: 'cached_at DESC',
    );
  }

  // ── Local-first invoice mirror (mob2 pattern) ──────────────────────
  //
  // When the user saves a new invoice offline, we want it to be visible
  // immediately in the InvoicesScreen + statement origin badges
  // alongside the pending_ops queue entry that drives the push. These
  // helpers shadow `pending_ops` into `invoices` + `invoice_lines` with
  // a temporary negative `oper_id` (we use -op_seq) and state=0.
  //
  // After the SyncService confirms the push, `confirmLocalInvoice`
  // rewrites the temp row to the real server-assigned oper_id and
  // flips state to 1. The next snapshot pull then `INSERT OR REPLACE`s
  // the same row with full server-canonical fields.

  /// Mirrors a just-saved invoice into the local `invoices` +
  /// `invoice_lines` tables with state=0 so the rest of the app
  /// (InvoicesScreen, origin badges, print path) treats it like any
  /// other invoice.
  Future<void> insertLocalInvoice({
    required int tempOperId,         // pass -op_seq
    required Map<String, dynamic> body,
    required String deviceUuid,
    required int? userId,
    required String? userName,
    required bool isReturn,
    required String refrenceId,      // e.g. '<device_uuid>-<op_seq>'
  }) async {
    final dbi = await db;
    final header = (body['header'] as Map?) ?? const {};
    final lines = ((body['lines'] as List?) ?? const [])
        .cast<Map<String, dynamic>>();
    var gross = 0.0;
    for (final l in lines) {
      gross += ((l['qty'] as num?)?.toDouble() ?? 0)
             * ((l['price'] as num?)?.toDouble() ?? 0);
    }
    final disc = (header['oper_disc_value'] as num?)?.toDouble() ?? 0;
    final net = (gross - disc).clamp(0, double.infinity).toDouble();
    final now = DateTime.now().millisecondsSinceEpoch;

    await dbi.transaction((txn) async {
      await txn.insert('invoices', {
        'oper_id':            tempOperId,
        'oper_code':          null,                     // server assigns
        'section_type_no':    isReturn ? 2 : 1,
        'basic_acc_id':       header['basic_acc_id'] ?? 0,
        'am_name':            header['am_name'],
        'int_oper_date':      header['int_oper_date'] ?? 0,
        'int_oper_due_date':  header['int_oper_due_date'] ?? 0,
        'oper_value':         gross,
        'oper_disc_value':    disc,
        'oper_net_value':     net,
        'notes':              header['notes'],
        'created_user_id':    userId,
        'created_user_name':  userName,
        'is_saved_in_server': 0,                        // local-only
        'refrence_id':        refrenceId,
        'sender_oper_id':     null,
        'origin_device_uuid': deviceUuid,
        'save_eror_mes':      null,
        'cached_at':          now,
        'modified_at':        now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

      // Lines.
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        final qty = (l['qty'] as num?)?.toDouble() ?? 0;
        final price = (l['price'] as num?)?.toDouble() ?? 0;
        await txn.insert('invoice_lines', {
          'oper_id':       tempOperId,
          'fat_item_no':   i + 1,
          'item_id':       l['item_id'] ?? 0,
          'item_name':     l['item_name'],
          'item_code':     l['item_code'],
          'unit_id':       l['unit_id'],
          'unit_data_id':  l['unit_data_id'],
          'unit_name':     l['unit_name'],
          'unit_convert':  (l['unit_convert'] as num?)?.toDouble() ?? 1,
          'fat_qty':       qty,
          'fat_price':     price,
          'fat_disc_value': 0.0,
          'fat_value':     qty * price,
          'fat_net_value': qty * price,
        });
      }
    });
  }

  /// Re-keys a temp local invoice to its server-assigned oper_id and
  /// flips the state machine to 1 (saved on server). Called from
  /// `SyncService` after a successful push.
  Future<void> confirmLocalInvoice({
    required int tempOperId,
    required int realOperId,
    int? realOperCode,
  }) async {
    final dbi = await db;
    await dbi.transaction((txn) async {
      // Lines first — keyed by oper_id so update them before the
      // header row's oper_id changes.
      await txn.update('invoice_lines',
          {'oper_id': realOperId},
          where: 'oper_id = ?', whereArgs: [tempOperId]);
      await txn.update('invoices', {
        'oper_id':            realOperId,
        'oper_code':          realOperCode,
        'is_saved_in_server': 1,
        'sender_oper_id':     realOperId,
        'save_eror_mes':      null,
        'modified_at':        DateTime.now().millisecondsSinceEpoch,
      }, where: 'oper_id = ?', whereArgs: [tempOperId]);
    });
  }

  /// Marks a local invoice as failed — state 88 for retryable
  /// (network/5xx) or 99 for validation (4xx). The error message is
  /// surfaced in the InvoicesScreen + future "failed ops" UI.
  Future<void> markLocalInvoiceFailed({
    required int tempOperId,
    required String error,
    required bool isValidation,
  }) async {
    await (await db).update('invoices', {
      'is_saved_in_server': isValidation ? 99 : 88,
      'save_eror_mes':      error,
      'modified_at':        DateTime.now().millisecondsSinceEpoch,
    }, where: 'oper_id = ?', whereArgs: [tempOperId]);
  }

  /// Removes a temp local invoice + its lines. Used when the user
  /// manually deletes a pending op from PendingOpsScreen.
  Future<void> deleteLocalInvoice(int tempOperId) async {
    final dbi = await db;
    await dbi.transaction((txn) async {
      await txn.delete('invoice_lines',
          where: 'oper_id = ?', whereArgs: [tempOperId]);
      await txn.delete('invoices',
          where: 'oper_id = ?', whereArgs: [tempOperId]);
    });
  }
}
