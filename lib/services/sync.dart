import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';

import '../api/client.dart';
import '../db/local.dart';
import 'auth.dart';

/// Two responsibilities:
///   1. `pullSnapshot()` — refresh local cache from /sync/snapshot.
///   2. `pushPending()`  — drain pending_ops to /api/mobile/v1/ops/*.
///
/// Both use a **single-flight Future** lock — the previous build's
/// race (two concurrent pushPending() calls hitting the same
/// SQLite row and double-POSTing) is mathematically impossible here:
/// concurrent callers `await` the same in-flight future instead of
/// starting a fresh one. See CLAUDE.md "double-post disaster".
class SyncService {
  SyncService._();
  static final SyncService instance = SyncService._();

  static const _kLastSyncAt = 'last_sync_at';
  static const _kMaxOperId  = 'last_max_oper_id';  // legacy, unused
  // Four rowversion watermarks for v2 sync — one per ERP table that
  // has a `timestamp` column. Stored as hex strings, sent on every
  // sync, refreshed from server response.
  static const _kSinceAcc  = 'sync_v2_since_acc';
  static const _kSinceAm   = 'sync_v2_since_am';
  static const _kSinceItem = 'sync_v2_since_item';
  static const _kSinceOper = 'sync_v2_since_oper';

  /// Migration version marker. Bumped whenever the server's sync
  /// semantics change in a way that requires the mobile to re-fetch
  /// previously-skipped data.
  ///
  /// Bump triggers an automatic one-time wipe of all 4 watermarks +
  /// mirror tables on the next sync. Then a fresh full snapshot
  /// rebuilds the cache from scratch.
  ///
  /// Version history:
  ///   1 — initial v2 release (sales/returns/collections/discount-vouchers only,
  ///       opening balances filtered out — bug)
  ///   2 — fix: movements query is independent of section_type filter
  ///       (opening balances now included). Existing devices need a
  ///       one-time full re-sync to pick up data that was skipped.
  ///   3 — fix: server now returns FULL history for accounts with any
  ///       changed movement in delta mode (previously only the changed
  ///       movements came down, which `mergeBatchStatements`'s
  ///       delete-then-insert per acc_id corrupted by replacing the
  ///       customer's full cache with just the 1-2 changed rows).
  ///       Devices on v=2 may have corrupted statement caches → wipe.
  ///   4 — adds customer_item_last_prices block. Existing devices on
  ///       v=3 have an empty last_prices table (the schema migration
  ///       creates it but doesn't populate). Forcing a full sync here
  ///       is the simplest way to populate it; the cost (~5MB once)
  ///       is acceptable.
  static const String _kSyncDataVersion = 'sync_data_version';
  static const String _expectedSyncDataVersion = '4';

  // Notifier so screens can rebuild when sync state changes (counts,
  // confirmations). Kept as a simple StreamController to avoid pulling
  // in provider/riverpod for Phase 1.
  final _changes = StreamController<SyncEvent>.broadcast();
  Stream<SyncEvent> get changes => _changes.stream;
  void _emit(SyncEvent e) {
    if (!_changes.isClosed) _changes.add(e);
  }

  /// Step-by-step progress text for the snapshot pull. Home screen
  /// listens to it and renders a small banner so the user can see
  /// what's happening during a long initial sync.
  final ValueNotifier<String?> progress = ValueNotifier<String?>(null);

  /// Numerical progress 0.0 → 1.0, paired with `progress` text.
  /// `null` = indeterminate (e.g., waiting on the server before we
  /// know total counts). The home banner shows a determinate
  /// LinearProgressIndicator when this is non-null.
  final ValueNotifier<double?> progressPercent = ValueNotifier<double?>(null);

  /// Last sync's persisted summary line — what landed in the cache.
  /// Surfaces under the header even after the spinner clears so the
  /// user has a concrete confirmation that data arrived.
  final ValueNotifier<String?> lastSummary = ValueNotifier<String?>(null);

  void _setProgress(String? text, {double? percent}) {
    if (progress.value != text) progress.value = text;
    if (progressPercent.value != percent) progressPercent.value = percent;
  }

  Future<DateTime?> lastSyncAt() async {
    final raw = await LocalDb.instance.getMeta(_kLastSyncAt);
    if (raw == null || raw.isEmpty) return null;
    return DateTime.tryParse(raw);
  }

  // ── Pull (server → local) ─────────────────────────────────────────

  Future<SnapshotResult>? _pullInFlight;

  /// Triggers a sync.
  ///
  /// `silent: true` (background auto-pulls): no progress text shown to
  /// the user, no banner update unless something actually changed. Used
  /// for app-resume + periodic foreground polls — rowversion deltas are
  /// cheap (~200ms / 1KB on no-change), so we can run them invisibly.
  ///
  /// `silent: false` (default — manual 🔄 press): shows the spinner,
  /// progress text, and updates the banner even on "no changes" so the
  /// user gets explicit feedback that the sync ran.
  Future<SnapshotResult> pullSnapshot({bool silent = false}) async {
    final inFlight = _pullInFlight;
    if (inFlight != null) return inFlight;
    final fut = _doPullSnapshot(silent: silent);
    _pullInFlight = fut;
    try { return await fut; }
    finally { _pullInFlight = null; }
  }

  /// Last successful pull's wall-clock — used to debounce auto-pulls so
  /// we don't hit the server multiple times in a row when foreground
  /// triggers stack (e.g., resume + timer firing within seconds).
  DateTime? _lastSuccessfulPull;
  bool isPullDebounced({Duration window = const Duration(seconds: 30)}) {
    final last = _lastSuccessfulPull;
    if (last == null) return false;
    return DateTime.now().difference(last) < window;
  }

  /// Single-call rowversion delta sync (v2):
  ///   • One HTTP call to /sync/snapshot/v2 with 4 rowversion watermarks
  ///   • Server returns ONLY rows changed since each watermark
  ///   • First sync (empty watermarks) returns everything
  ///   • DB-switch detected via watermark-too-large → server forces
  ///     full payload + db_changed=true → mobile wipes mirrors
  ///
  /// Replaces the previous two-phase (meta + customers-bulk loop)
  /// approach: rowversion delta is more precise (catches edits to
  /// existing rows, not just new ones) and a single call is simpler
  /// + faster for the common case (no changes ⇒ ~200ms).
  static const int _bulkBatchSize = 50;  // legacy, unused by v2

  Future<SnapshotResult> _doPullSnapshot({bool silent = false}) async {
    final user = await AuthService.instance.currentUser();
    if (user == null) {
      throw ApiException('no_user', 'لا يوجد مستخدم نشط');
    }
    final token = user['token'] as String;

    // ═══ Version migration ═══════════════════════════════════════════
    // If the saved sync_data_version differs from what this build
    // expects, wipe watermarks + mirrors so the next call is a full
    // snapshot. This catches cases where a prior version had a bug
    // that filtered some rows out (e.g., section 194 opening balances)
    // — without this, the mobile would keep doing incremental syncs
    // that never picks up the previously-skipped data.
    final savedVer = await LocalDb.instance.getMeta(_kSyncDataVersion);
    if (savedVer != _expectedSyncDataVersion) {
      dev.log('[sync] migration: data version $savedVer → '
              '$_expectedSyncDataVersion. Wiping watermarks + mirrors.',
          name: 'tafaseel');
      // Migrations always show progress — they take long enough that
      // silent execution would feel like a hang to the user.
      _setProgress('تحديث آليّة المزامنة...');
      await LocalDb.instance.setMeta(_kSinceAcc, '');
      await LocalDb.instance.setMeta(_kSinceAm, '');
      await LocalDb.instance.setMeta(_kSinceItem, '');
      await LocalDb.instance.setMeta(_kSinceOper, '');
      await LocalDb.instance.wipeMirrors();
      await LocalDb.instance.setMeta(
          _kSyncDataVersion, _expectedSyncDataVersion);
    }

    // Load current rowversion watermarks (4 of them — empty on first sync).
    final sinceAcc  = await LocalDb.instance.getMeta(_kSinceAcc);
    final sinceAm   = await LocalDb.instance.getMeta(_kSinceAm);
    final sinceItem = await LocalDb.instance.getMeta(_kSinceItem);
    final sinceOper = await LocalDb.instance.getMeta(_kSinceOper);
    final isFirstSync =
        (sinceAcc == null || sinceAcc.isEmpty) &&
        (sinceAm  == null || sinceAm.isEmpty)  &&
        (sinceItem == null || sinceItem.isEmpty) &&
        (sinceOper == null || sinceOper.isEmpty);

    try {
      // Silent runs skip ALL progress updates — a 200ms delta call
      // shouldn't paint a banner that flickers on screen and disappears.
      // We still mutate progress.value=null in the finally block so any
      // banner from a prior loud run gets cleared.
      void show(String? text, {double? percent}) {
        if (silent) return;
        _setProgress(text, percent: percent);
      }
      show(isFirstSync
          ? 'جاري التحميل من السيرفر...'
          : 'جاري جلب التحديثات...', percent: 0.05);
      final resp = await ApiClient.instance.snapshotV2(
        token: token,
        sinceAcc:  sinceAcc,
        sinceAm:   sinceAm,
        sinceItem: sinceItem,
        sinceOper: sinceOper,
      );
      show('استلام البيانات...', percent: 0.30);

      // ═══ DB-switch detection ═════════════════════════════════════
      // Server signals when the watermark exceeds its own MAX(rowversion)
      // — i.e. the operator switched DBs. Wipe mirrors so old acc_ids
      // don't linger in cached_statements / invoices / invoice_lines.
      final dbChanged = resp['db_changed'] == true;
      if (dbChanged) {
        // DB-switch is loud regardless of silent flag — the user must
        // see this because it explains why their cache just got wiped.
        _setProgress('تم تبديل قاعدة البيانات — تنظيف الكاش القديم...');
        await LocalDb.instance.wipeMirrors();
      }

      // ═══ Apply each delta block ═══════════════════════════════════
      final customers = ((resp['customers'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final items = ((resp['items'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final defaults = ((resp['defaults'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final discounts = ((resp['discounts'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final operations = ((resp['operations'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final invoiceLines = ((resp['invoice_lines'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final movements = ((resp['movements'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final affectedAccIds = ((resp['affected_acc_ids'] as List?) ?? const [])
          .map((e) => (e is num) ? e.toInt() : int.tryParse('$e') ?? 0)
          .where((v) => v > 0)
          .toList();

      if (customers.isNotEmpty) {
        show('حفظ ${customers.length} عميل...', percent: 0.45);
        await LocalDb.instance.upsertCustomers(customers);
      }
      if (items.isNotEmpty) {
        show('حفظ ${items.length} صنف...', percent: 0.60);
        await LocalDb.instance.upsertItems(items);
      }
      // Defaults + discounts ship full every time (tiny tables).
      await LocalDb.instance.upsertDefaults(defaults);
      await LocalDb.instance.upsertItemDiscounts(discounts);

      // Last-sale prices per (customer, item). On first sync (and
      // db_changed) the server ships every pair → replaceAll: true so
      // we start clean. On delta the server only ships pairs whose
      // backing invoice changed → row-by-row REPLACE keeps the rest.
      final lastPrices = ((resp['customer_item_last_prices'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      if (lastPrices.isNotEmpty || isFirstSync || dbChanged) {
        await LocalDb.instance.upsertCustomerItemLastPrices(
          lastPrices,
          replaceAll: isFirstSync || dbChanged,
        );
      }

      if (operations.isNotEmpty) {
        show('حفظ ${operations.length} عمليّة...', percent: 0.75);
        // Filter to invoice/return only — sanads (101) + discount
        // vouchers (132) don't go in the invoices mirror, but we still
        // get them in `operations` for the audit/origin trail. We keep
        // sales+returns only here because that's what the InvoicesScreen
        // expects to render.
        final salesAndReturns = operations
            .where((o) => (o['section_type_no'] as int? ?? 0) <= 2)
            .toList();
        await LocalDb.instance.upsertInvoices(salesAndReturns);
      }
      if (invoiceLines.isNotEmpty) {
        show('حفظ ${invoiceLines.length} سطر فاتورة...',
            percent: 0.90);
        await LocalDb.instance.upsertInvoiceLines(invoiceLines);
      }

      // ═══ Refresh statement caches for affected customers ═════════
      // The server tells us which customer accounts had any movement
      // change. We rebuild their per-account cached_statements row by
      // grouping the `movements` list. Anything not affected stays
      // cached as-is — which is exactly the delta-correctness property.
      if (affectedAccIds.isNotEmpty) {
        show('تحديث كشوف ${affectedAccIds.length} عميل...');
        final byAcc = <String, dynamic>{};
        // Build a map: acc_id (str) → {movements: [...], totals: {...}}.
        final perAcc = <int, List<Map<String, dynamic>>>{};
        for (final m in movements) {
          final acc = (m['acc_id'] as num?)?.toInt() ?? 0;
          if (acc <= 0) continue;
          perAcc.putIfAbsent(acc, () => []).add(m);
        }
        // Build customer name lookup so the cached statement carries
        // a display_name (the statement screen reads it to show in the
        // header).
        final nameByAcc = <int, String>{};
        for (final c in customers) {
          final acc = (c['acc_id'] as num?)?.toInt() ?? 0;
          final n = (c['am_name'] as String?) ?? '';
          if (acc > 0) nameByAcc[acc] = n;
        }
        for (final acc in affectedAccIds) {
          final mvs = perAcc[acc] ?? const [];
          double sales = 0, returnsT = 0, debit = 0, credit = 0;
          for (final m in mvs) {
            final d = (m['debit'] as num?)?.toDouble() ?? 0;
            final c = (m['credit'] as num?)?.toDouble() ?? 0;
            debit += d; credit += c;
            final isReturn = m['is_return'] == true;
            final tn = (m['type_name'] as String?) ?? '';
            if (isReturn) returnsT += c;
            else if (d > 0 && !tn.contains('افتتاحي')) sales += d;
          }
          // Look up balance from local customers cache (may have just
          // been updated by upsertCustomers above).
          final cust = await LocalDb.instance.customerByAccId(acc);
          final bal  = (cust?['balance'] as num?)?.toDouble() ?? 0;
          byAcc[acc.toString()] = {
            'account': {
              'acc_id': acc,
              'display_name': nameByAcc[acc] ?? cust?['am_name'] ?? '',
              'current_balance': bal,
              'start_balance': 0.0,
            },
            'movements': mvs,
            'totals': {
              'sales': double.parse(sales.toStringAsFixed(2)),
              'returns': double.parse(returnsT.toStringAsFixed(2)),
              'debit': double.parse(debit.toStringAsFixed(2)),
              'credit': double.parse(credit.toStringAsFixed(2)),
              'net': double.parse((debit - credit).toStringAsFixed(2)),
            },
          };
        }
        // Period: rowversion delta doesn't carry one — use a wide
        // window. Mobile statement screen overrides _from/_to from the
        // cache anyway only when no explicit user value is set.
        await LocalDb.instance.mergeBatchStatements(
          byAcc, from: 20200101, to: 21000101);
      }

      // Print settings (tiny, always full).
      Map<String, dynamic>? _asMap(dynamic v) =>
          v is Map ? v.cast<String, dynamic>() : null;
      final branding = _asMap(resp['branding']);
      final invSet   = _asMap(resp['invoice_settings']);
      final stmtSet  = _asMap(resp['statement_settings']);
      if (branding != null) await LocalDb.instance.setSettings('branding', branding);
      if (invSet   != null) await LocalDb.instance.setSettings('invoice_settings', invSet);
      if (stmtSet  != null) await LocalDb.instance.setSettings('statement_settings', stmtSet);

      // ═══ Save new watermarks for next sync ═══════════════════════
      final wm = (resp['watermarks'] as Map?) ?? const {};
      Future<void> saveIfPresent(String key, String wmKey) async {
        final v = wm[wmKey];
        if (v is String && v.isNotEmpty) {
          await LocalDb.instance.setMeta(key, v);
        }
      }
      await saveIfPresent(_kSinceAcc,  'acc_head_times');
      await saveIfPresent(_kSinceAm,   'am_t_stamp');
      await saveIfPresent(_kSinceItem, 'item_t_items');
      await saveIfPresent(_kSinceOper, 'oper_head_times');

      final serverTime = (resp['server_time'] as String?) ?? '';
      if (serverTime.isNotEmpty) {
        await LocalDb.instance.setMeta(_kLastSyncAt, serverTime);
      }

      // Statement default period — mirror the web's /statement
      // defaults (myconstant.bigin_date / end_date). The statement
      // screen reads these to populate "من / إلى" instead of
      // hard-coding a current-year window.
      final period = _asMap(resp['stmt_period']);
      if (period != null) {
        final pf = (period['from'] as num?)?.toInt() ?? 0;
        final pt = (period['to']   as num?)?.toInt() ?? 0;
        if (pf > 0) await LocalDb.instance.setMeta('stmt_period_from', '$pf');
        if (pt > 0) await LocalDb.instance.setMeta('stmt_period_to',   '$pt');
      }

      // Summary banner under the home header.
      //
      // Silent (background) pulls update the banner ONLY when something
      // changed — empty pulls leave the prior summary alone so the user
      // doesn't see "لا تحديثات" flicker every 2 minutes.
      //
      // Loud pulls (manual 🔄 press) always update so the user gets
      // explicit feedback that the sync ran.
      final hadChanges = customers.isNotEmpty || items.isNotEmpty
          || operations.isNotEmpty || affectedAccIds.isNotEmpty;
      if (isFirstSync || dbChanged) {
        lastSummary.value =
            '${customers.length} عميل · ${items.length} صنف · '
            '${operations.length} عمليّة · ${affectedAccIds.length} كشف';
      } else if (hadChanges) {
        lastSummary.value =
            'تحديث: ${operations.length} عمليّة · '
            '${customers.length} عميل';
      } else if (!silent) {
        lastSummary.value = 'لا تحديثات';
      }

      _lastSuccessfulPull = DateTime.now();
      _emit(SyncEvent.snapshotApplied);
      return SnapshotResult(
        customerCount: customers.length,
        itemCount: items.length,
        defaultsCount: defaults.length,
        discountsCount: discounts.length,
        serverTime: serverTime,
        isFull: isFirstSync || dbChanged,
      );
    } finally {
      // Always clear progress on exit — even silent runs may have set
      // text via the dbChanged branch (which shows regardless of silent).
      _setProgress(null);
    }
  }

  // ── Push (local → server) ─────────────────────────────────────────

  Future<PushResult>? _pushInFlight;

  /// Drains pending_ops. Returns counts. Safe to call concurrently —
  /// later callers share the in-flight future.
  Future<PushResult> pushPending() async {
    final inFlight = _pushInFlight;
    if (inFlight != null) return inFlight;
    final fut = _doPushPending();
    _pushInFlight = fut;
    try { return await fut; }
    finally { _pushInFlight = null; }
  }

  Future<PushResult> _doPushPending() async {
    final user = await AuthService.instance.currentUser();
    if (user == null) {
      return PushResult(ok: 0, failed: 0, retried: 0,
          error: 'no active user');
    }
    final token = user['token'] as String;
    final deviceUuid = await AuthService.instance.deviceUuid();

    final ops = await LocalDb.instance.listPushable();
    var ok = 0, failed = 0, retried = 0;
    String? lastError;

    for (final row in ops) {
      final opId = row['op_id'] as int;
      final opSeq = row['op_seq'] as int;
      final opType = row['op_type'] as String;
      Map<String, dynamic> body;
      try {
        body = jsonDecode(row['body_json'] as String) as Map<String, dynamic>;
      } catch (e) {
        await LocalDb.instance.markFailed(opId, 'invalid body_json: $e',
            retryable: false);
        failed++;
        continue;
      }

      await LocalDb.instance.markSent(opId);
      try {
        final resp = await ApiClient.instance.postOp(
          token: token, opType: opType, deviceUuid: deviceUuid,
          opSeq: opSeq, body: body,
        );
        // Server returns either server_oper_id (invoice/return/collection)
        // or server_am_id (customer). Either is the canonical id we cache.
        final serverOperId = (resp['server_oper_id'] as int?)
            ?? (resp['server_am_id'] as int?);
        await LocalDb.instance.markConfirmed(opId, serverOperId);

        // For invoice/return ops the local mirror has a temp row
        // keyed by `-op_seq` (state=0). Promote it to the real server
        // oper_id + state=1 so the InvoicesScreen and origin badges
        // pick up the canonical record without waiting for the next
        // snapshot pull.
        if ((opType == 'invoice' || opType == 'return') &&
            serverOperId != null) {
          final operCode = (resp['oper_code'] as int?);
          await LocalDb.instance.confirmLocalInvoice(
            tempOperId: -opSeq,
            realOperId: serverOperId,
            realOperCode: operCode,
          );
        }
        // Server-PDF prefetch removed — Native PDF builder renders
        // straight from the local mirror, no server round-trip.

        // Customer ops carry a temp negative (am_id, acc_id) pair
        // assigned at offline-create time. Now that the server has the
        // real ids, swap them everywhere — customers row + any
        // pending_ops still pointing at the temp acc_id.
        if (opType == 'customer') {
          final newAmId = resp['server_am_id'] as int?;
          final newAccId = resp['server_acc_id'] as int?;
          final tempAccId = row['affected_acc_id'] as int?;
          if (newAmId != null && newAccId != null
              && tempAccId != null && tempAccId < 0) {
            final c = await LocalDb.instance.customerByAccId(tempAccId);
            if (c != null) {
              await LocalDb.instance.replaceCustomerIds(
                oldAmId: c['am_id'] as int,
                oldAccId: tempAccId,
                newAmId: newAmId,
                newAccId: newAccId,
              );
            }
          }
        }
        ok++;
        _emit(SyncEvent.opConfirmed);
      } on ApiException catch (e) {
        if (e.code == 'unauthorized') {
          // Token died mid-push. Stop here; the next user action will
          // route to login. We deliberately leave the row in 'sent' so
          // the next push retries it (idempotent at server side).
          lastError = e.message;
          break;
        }
        if (e.code == 'validation') {
          await LocalDb.instance.markFailed(opId, e.message, retryable: false);
          if (opType == 'invoice' || opType == 'return') {
            await LocalDb.instance.markLocalInvoiceFailed(
              tempOperId: -opSeq, error: e.message, isValidation: true,
            );
          }
          failed++;
        } else {
          // network / 5xx → retryable
          await LocalDb.instance.markFailed(opId, e.message, retryable: true);
          if (opType == 'invoice' || opType == 'return') {
            await LocalDb.instance.markLocalInvoiceFailed(
              tempOperId: -opSeq, error: e.message, isValidation: false,
            );
          }
          retried++;
          lastError = e.message;
        }
      } catch (e) {
        await LocalDb.instance.markFailed(opId, e.toString(), retryable: true);
        if (opType == 'invoice' || opType == 'return') {
          await LocalDb.instance.markLocalInvoiceFailed(
            tempOperId: -opSeq, error: e.toString(), isValidation: false,
          );
        }
        retried++;
        lastError = e.toString();
      }
    }
    final result = PushResult(ok: ok, failed: failed,
        retried: retried, error: lastError);
    _emit(SyncEvent.pushAttempted);
    // Confirmed ops → server state changed (balances, stocks). Pull a
    // fresh snapshot in the background so the next render shows the
    // canonical numbers instead of relying on the optimistic overlay.
    if (ok > 0) {
      pullSnapshot().then((_) {}, onError: (_) {});
    }
    return result;
  }

  /// First-login "prepare for offline" task. Walks every cached
  /// customer and pulls their full-year statement so the app is fully
  /// usable offline for any customer the user opens.
  Future<void> prepareOfflineForAllCustomers({
    void Function(int done, int total)? onProgress,
  }) async {
    final user = await AuthService.instance.currentUser();
    if (user == null) return;
    final token = user['token'] as String;
    final customers = await LocalDb.instance.allCustomers();
    final total = customers.length;
    onProgress?.call(0, total);
    final now = DateTime.now();
    final fromInt = now.year * 10000 + 1 * 100 + 1;
    final toInt   = now.year * 10000 + now.month * 100 + now.day;
    var done = 0;
    for (final c in customers) {
      final accId = c['acc_id'] as int;
      try {
        final resp = await ApiClient.instance.customerStatement(
          token: token, accId: accId, from: fromInt, to: toInt,
        );
        await LocalDb.instance
            .cacheStatement(accId, fromInt, toInt, resp);
      } catch (_) { /* skip — try next customer */ }
      done++;
      onProgress?.call(done, total);
      await Future.delayed(const Duration(milliseconds: 80));
    }
    await LocalDb.instance.setMeta(
        'prepared_offline_at', DateTime.now().toIso8601String());
  }

  Future<bool> isOfflinePrepared() async {
    final v = await LocalDb.instance.getMeta('prepared_offline_at');
    return v != null && v.isNotEmpty;
  }

  void dispose() {
    _changes.close();
  }
}

class SnapshotResult {
  final int customerCount;
  final int itemCount;
  final int defaultsCount;
  final int discountsCount;
  final String serverTime;
  final bool isFull;
  SnapshotResult({
    required this.customerCount, required this.itemCount,
    required this.defaultsCount, required this.discountsCount,
    required this.serverTime, required this.isFull,
  });
}

class PushResult {
  final int ok;
  final int failed;
  final int retried;
  final String? error;
  PushResult({required this.ok, required this.failed,
      required this.retried, this.error});
  bool get hasNetworkTrouble => retried > 0 && ok == 0;
}

enum SyncEvent { snapshotApplied, pushAttempted, opConfirmed, opFailed }
