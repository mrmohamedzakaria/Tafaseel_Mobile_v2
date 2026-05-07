import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../api/client.dart';
import '../db/local.dart';
import '../services/auth.dart';
import '../services/print_service.dart';
import '../services/sync.dart';

/// Account statement (كشف حساب) — fetched live from the server.
///
/// We don't cache statement movements offline because they're a strict
/// view of GL state; showing stale numbers would be misleading. When
/// offline, we surface a clear error rather than rendering a snapshot.
class StatementScreen extends StatefulWidget {
  final int accId;
  final String amName;
  const StatementScreen({
    super.key,
    required this.accId,
    required this.amName,
  });

  @override
  State<StatementScreen> createState() => _StatementScreenState();
}

class _StatementScreenState extends State<StatementScreen> {
  // Default range: from start of current year through today. Keeps the
  // first render cheap on long-running customers; the user can widen
  // freely via the date pickers.
  late DateTime _from;
  late DateTime _to;
  bool _loading = false;
  bool _printingStatement = false;
  String? _error;
  Map<String, dynamic>? _data;
  DateTime? _dataFetchedAt;
  bool _isStaleFromCache = false;
  int? _printingFor;  // oper_id whose PDF is currently being fetched
  int _pendingMatchedCount = 0;  // pending_ops merged into the view
  // Origin map: oper_id → origin_device_uuid (NULL = web/server, else a
  // mobile UUID). Populated once per `_load` from the local invoices
  // mirror so each movement row can show a badge without a per-row query.
  Map<int, String?> _originByOperId = const {};
  String? _myDeviceUuid;

  @override
  void initState() {
    super.initState();
    // Defaults populated from myconstant via the snapshot (saved to
    // device_meta as `stmt_period_from` / `stmt_period_to`). Falls
    // back to a wide range when the meta isn't set yet.
    _from = DateTime(2014, 1, 1);
    _to = DateTime.now();
    AuthService.instance.deviceUuid().then((uuid) {
      if (mounted) setState(() => _myDeviceUuid = uuid);
    });
    _hydratePeriodFromMeta().then((_) => _load());
  }

  Future<void> _hydratePeriodFromMeta() async {
    final fromStr = await LocalDb.instance.getMeta('stmt_period_from');
    final toStr   = await LocalDb.instance.getMeta('stmt_period_to');
    final fromInt = int.tryParse(fromStr ?? '') ?? 0;
    final toInt   = int.tryParse(toStr   ?? '') ?? 0;
    if (!mounted) return;
    setState(() {
      if (fromInt > 0) _from = _intToDate(fromInt) ?? _from;
      if (toInt > 0) _to = _intToDate(toInt) ?? _to;
    });
  }

  Future<void> _load() async {
    setState(() { _loading = true; _error = null; });
    // First: try the local cache. If a previous open already fetched
    // this customer's statement, we render it instantly + show a stale
    // chip if the data is older than 5 minutes.
    final cached = await LocalDb.instance.getCachedStatement(widget.accId);
    if (cached != null) {
      final merged = await _mergePendingIntoData(cached.data);
      final originMap = await _loadOriginsForMovements(
          merged['movements'] as List? ?? const []);
      if (mounted) {
        setState(() {
          _data = merged;
          _dataFetchedAt = cached.fetchedAt;
          _isStaleFromCache = false;
          _originByOperId = originMap;
        });
        _from = _intToDate(cached.from) ?? _from;
        _to   = _intToDate(cached.to)   ?? _to;
      }
      if (mounted) setState(() => _loading = false);
      return;
    }
    // No cache — fetch on demand. This is the new path after we
    // dropped bulk statement prefetching from /sync/snapshot/v2.
    await _fetchFromServer(showLoadingState: true);
  }

  /// Fetch this customer's statement from the server and persist it
  /// in `cached_statements`. Called when no cache exists OR when the
  /// user pulls to refresh.
  Future<void> _fetchFromServer({required bool showLoadingState}) async {
    if (showLoadingState && mounted) {
      setState(() { _loading = true; _error = null; });
    }
    try {
      final user = await AuthService.instance.currentUser();
      if (user == null) {
        if (mounted) {
          setState(() => _error = 'لم يتم تسجيل الدخول');
        }
        return;
      }
      final token = user['token'] as String;
      final resp = await ApiClient.instance.customerStatement(
        token: token,
        accId: widget.accId,
        from: _dateToInt(_from),
        to: _dateToInt(_to),
      );
      // Persist to local cache so subsequent opens are instant + offline.
      await LocalDb.instance.mergeBatchStatements(
        {widget.accId.toString(): resp},
        from: _dateToInt(_from),
        to:   _dateToInt(_to),
      );
      final merged = await _mergePendingIntoData(resp);
      final originMap = await _loadOriginsForMovements(
          merged['movements'] as List? ?? const []);
      if (mounted) {
        setState(() {
          _data = merged;
          _dataFetchedAt = DateTime.now();
          _isStaleFromCache = false;
          _originByOperId = originMap;
          _error = null;
        });
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() => _error = 'فشل تحميل الكشف: ${e.message}');
      }
    } catch (e) {
      // Likely offline — show pending overlay if any, else a clear msg.
      final pendingOnly = await _mergePendingIntoData({
        'account': {
          'acc_id': widget.accId,
          'display_name': widget.amName,
          'current_balance': 0,
          'start_balance': 0,
        },
        'movements': const <dynamic>[],
        'totals': {'sales': 0, 'returns': 0, 'debit': 0, 'credit': 0, 'net': 0},
      });
      final pendingMovements = pendingOnly['movements'] as List;
      if (mounted) {
        setState(() {
          _data = pendingMovements.isNotEmpty ? pendingOnly : null;
          _error = pendingMovements.isNotEmpty
              ? null
              : 'تعذّر تحميل الكشف. تأكّد من الاتصال بالإنترنت ثم أعد المحاولة.';
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  int _dateToInt(DateTime d) =>
      d.year * 10000 + d.month * 100 + d.day;

  DateTime? _intToDate(int yyyymmdd) {
    if (yyyymmdd <= 0) return null;
    return DateTime(yyyymmdd ~/ 10000,
        (yyyymmdd ~/ 100) % 100,
        yyyymmdd % 100);
  }

  /// Build pseudo-movements from local pending_ops for this customer
  /// and prepend them to the server's movement list. Each carries
  /// `_is_pending: true` so the row tile can render a yellow chip.
  /// Totals + balance are also adjusted so the summary card stays
  /// consistent with what's displayed in the list.
  Future<Map<String, dynamic>> _mergePendingIntoData(
      Map<String, dynamic> data) async {
    final pending = await LocalDb.instance.listPushable();
    // Robust comparison: sqflite returns INTEGER columns as int, but
    // a corrupted/older row might have it as a String. Normalize both
    // sides through int parsing so a mismatched type doesn't silently
    // hide pending ops.
    final wantedAccId = widget.accId;
    final mine = pending.where((p) {
      final raw = p['affected_acc_id'];
      if (raw == null) return false;
      if (raw is int) return raw == wantedAccId;
      final asInt = int.tryParse(raw.toString());
      return asInt != null && asInt == wantedAccId;
    }).toList();
    _pendingMatchedCount = mine.length;
    if (mine.isEmpty) return data;

    final merged = Map<String, dynamic>.from(data);
    final movements = List<dynamic>.from(
        (merged['movements'] as List?) ?? const []);

    final today = DateTime.now();
    final todayInt = today.year * 10000 + today.month * 100 + today.day;

    double extraDebit = 0, extraCredit = 0;
    double extraSales = 0, extraReturns = 0;
    for (final p in mine) {
      final type = p['op_type'] as String;
      final delta = (p['delta_amount'] as num?)?.toDouble() ?? 0;
      // Map op_type → the cosmetic type_name + debit/credit pair the
      // statement renderer already understands. delta is +N for sale,
      // -N for return / collection (already signed at op-creation time).
      final isReturn = type == 'return';
      final isInvoice = type == 'invoice';
      final isCollection = type == 'collection';
      final amount = delta.abs();
      final typeName = isInvoice
          ? 'فاتورة المبيعات'
          : isReturn
              ? 'فاتورة مردود المبيعات'
              : isCollection
                  ? 'دفعة من الحساب'
                  : type;
      final debit = isInvoice ? amount : 0.0;
      final credit = (isReturn || isCollection) ? amount : 0.0;
      // Try to read the user-picked oper date AND notes from body_json.
      // Falling back to today only if the user didn't pick an explicit
      // date (shouldn't happen — both screens ship a date — but defensive).
      String? bodyNote;
      int actualDateInt = todayInt;
      try {
        final body = jsonDecode(p['body_json'] as String) as Map<String, dynamic>;
        if (isInvoice || isReturn) {
          final h = body['header'] as Map<String, dynamic>?;
          bodyNote = (h?['notes'] as String?)?.trim();
          final hdrDate = (h?['int_oper_date'] as num?)?.toInt();
          if (hdrDate != null && hdrDate > 0) actualDateInt = hdrDate;
        } else if (isCollection) {
          bodyNote = (body['notes'] as String?)?.trim();
          final colDate = (body['int_oper_date'] as num?)?.toInt();
          if (colDate != null && colDate > 0) actualDateInt = colDate;
        }
      } catch (_) {/* ignore */}

      movements.add({
        'date_int':  actualDateInt,
        'oper_id':   0,                  // local-only, no server id yet
        'oper_code': 'قيد الرفع',
        'type_name': typeName,
        'debit':     debit,
        'credit':    credit,
        'notes':     bodyNote,
        'is_return': isReturn,
        '_is_pending': true,             // for UI styling
        '_local_op_id': p['op_id'],      // for fallback printing
        '_local_body_json': p['body_json'],
      });

      extraDebit += debit;
      extraCredit += credit;
      if (isInvoice) extraSales += debit;
      if (isReturn)  extraReturns += credit;
    }

    // Sort the merged list by date_int ascending so pending ops slot in
    // chronologically with the server's movements (server returns
    // oldest-first; we mirror that). Tie-break: server-confirmed rows
    // (oper_id > 0) come before pending rows on the same date so the
    // user can see "today's confirmed sale, then today's pending sale".
    movements.sort((a, b) {
      final ad = (a['date_int'] as num?)?.toInt() ?? 0;
      final bd = (b['date_int'] as num?)?.toInt() ?? 0;
      if (ad != bd) return ad.compareTo(bd);
      final ap = a['_is_pending'] == true ? 1 : 0;
      final bp = b['_is_pending'] == true ? 1 : 0;
      return ap.compareTo(bp);
    });
    merged['movements'] = movements;

    final account = Map<String, dynamic>.from(
        (merged['account'] as Map?) ?? const {});
    final curBal = (account['current_balance'] as num?)?.toDouble() ?? 0;
    account['current_balance'] = curBal + extraDebit - extraCredit;
    merged['account'] = account;

    final totals = Map<String, dynamic>.from(
        (merged['totals'] as Map?) ?? const {});
    totals['sales']   = ((totals['sales']   as num?)?.toDouble() ?? 0) + extraSales;
    totals['returns'] = ((totals['returns'] as num?)?.toDouble() ?? 0) + extraReturns;
    totals['debit']   = ((totals['debit']   as num?)?.toDouble() ?? 0) + extraDebit;
    totals['credit']  = ((totals['credit']  as num?)?.toDouble() ?? 0) + extraCredit;
    totals['net']     = ((totals['debit']  as num?)?.toDouble() ?? 0) -
                       ((totals['credit'] as num?)?.toDouble() ?? 0);
    merged['totals'] = totals;

    return merged;
  }

  Future<void> _pickDate({required bool isFrom}) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: isFrom ? _from : _to,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 1)),
      locale: const Locale('ar'),
    );
    if (picked == null) return;
    setState(() {
      if (isFrom) {
        _from = picked;
      } else {
        _to = picked;
      }
    });
    await _load();
  }

  Future<void> _printInvoice(int operId) async {
    setState(() => _printingFor = operId);
    try {
      // Look up the movement in the local statement data so we can
      // build a Dart-rendered PDF without any network round-trip.
      // This makes printing 100 % offline regardless of cache state.
      final mvs = ((_data?['movements'] as List?) ?? const [])
          .cast<Map<String, dynamic>>();
      final m = mvs.firstWhere(
        (e) => (e['oper_id'] as int? ?? 0) == operId,
        orElse: () => const {},
      );
      if (m.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('الفاتورة غير موجودة في الكشف الحالي'),
        ));
        return;
      }
      // Reconstruct minimal body for the local PDF builder.
      final body = <String, dynamic>{
        'header': {
          // Pass acc_id so PrintService can pull the customer's
          // current balance and render the "السابق / إجمالي الحساب"
          // card on the invoice.
          'basic_acc_id':    widget.accId,
          'int_oper_date':   m['date_int'],
          'int_oper_due_date': 0,
          'oper_disc_value': 0,
          'notes':           m['notes'],
          'am_name':         widget.amName,
        },
        // We don't have line items in the local statement view; the
        // PDF will show the invoice header + total only. Acceptable
        // offline trade-off — no server round-trip needed.
        'lines': [
          {
            'item_id': 0,
            'type_id': 0, 'unit_id': 0, 'unit_data_id': 0,
            'unit_name': '',
            'unit_convert': 1.0,
            'qty': 1.0,
            // Returns book to credit, sales/invoices to debit. Pick
            // whichever side carries a value so the receipt amount
            // matches the movement.
            'price': () {
              final d = (m['debit']  as num?)?.toDouble() ?? 0;
              final c = (m['credit'] as num?)?.toDouble() ?? 0;
              return d > 0 ? d : c;
            }(),
            'item_name': (m['type_name']?.toString() ?? '').trim(),
            // oper_code arrives as int from JSON; normalize to string
            // so the PDF builder's String-typed cell render works.
            'item_code': (m['oper_code']?.toString() ?? '').trim(),
          },
        ],
      };
      final isReturn = m['is_return'] == true;
      await PrintService.instance.printInvoice(
        context: context,
        type: isReturn ? 'return' : 'invoice',
        body: body,
        serverOperId: operId,
        customerName: widget.amName,
      );
    } finally {
      if (mounted) setState(() => _printingFor = null);
    }
  }

  Future<void> _printStatement() async {
    if (_data == null) return;
    
    await PrintService.instance.printStatement(
      context: context,
      data: _data!,
      customerName: widget.amName,
      from: _from,
      to: _to,
    );
    
    if (mounted) setState(() => _printingStatement = false);
  }

  String _fmtDateInt(int yyyymmdd) {
    if (yyyymmdd <= 0) return '-';
    final y = yyyymmdd ~/ 10000;
    final m = (yyyymmdd ~/ 100) % 100;
    final d = yyyymmdd % 100;
    return '${d.toString().padLeft(2, '0')}/${m.toString().padLeft(2, '0')}/$y';
  }

  String _fmtDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  String _fmtMoney(num n) => n.toStringAsFixed(2);

  /// Looks up `origin_device_uuid` for every movement that has a real
  /// `oper_id` (server-side). Done in one DB roundtrip via the
  /// invoices mirror; pending/local-only movements are skipped (they
  /// don't have an oper_id yet).
  Future<Map<int, String?>> _loadOriginsForMovements(List movements) async {
    final ids = <int>{};
    for (final m in movements) {
      if (m is! Map) continue;
      final id = (m['oper_id'] as num?)?.toInt();
      if (id != null && id > 0) ids.add(id);
    }
    if (ids.isEmpty) return const {};
    final out = <int, String?>{};
    for (final id in ids) {
      final inv = await LocalDb.instance.getInvoice(id);
      if (inv != null) {
        out[id] = inv['origin_device_uuid'] as String?;
      }
    }
    return out;
  }

  /// Tiny coloured pill: 🟢 سيرفر / 📱 جهازي / 🔵 جهاز آخر.
  /// Renders nothing when origin is unknown (e.g. opening-balance rows
  /// with oper_id == 0).
  Widget? _originBadge(int operId) {
    if (operId <= 0) return null;
    if (!_originByOperId.containsKey(operId)) return null;
    final origin = _originByOperId[operId];
    final (label, color) = origin == null
        ? ('🟢', Colors.green.shade700)
        : (_myDeviceUuid != null && origin == _myDeviceUuid
            ? ('📱', Colors.blue.shade700)
            : ('🔵', Colors.purple.shade700));
    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(3),
        ),
        child: Text(label, style: TextStyle(fontSize: 10, color: color)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: Text('كشف حساب — ${widget.amName}'),
          actions: [
            if (_data != null)
              IconButton(
                icon: _printingStatement
                    ? const SizedBox(
                        width: 18, height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.print_outlined),
                tooltip: 'طباعة الكشف',
                onPressed: _printingStatement ? null : _printStatement,
              ),
            IconButton(
              icon: _loading
                  ? const SizedBox(
                      width: 18, height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.refresh),
              onPressed: _loading ? null : _load,
            ),
          ],
        ),
        body: Column(
          children: [
            _datesBar(),
            const Divider(height: 1),
            if (_isStaleFromCache && _data != null) _staleBanner(),
            if (_pendingMatchedCount > 0) _pendingBanner(),
            if (_data != null) _summaryCard(),
            Expanded(child: _body()),
          ],
        ),
      ),
    );
  }

  Widget _pendingBanner() {
    return Container(
      width: double.infinity,
      color: Colors.amber.shade100,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(children: [
        Icon(Icons.cloud_upload_outlined,
            color: Colors.amber.shade800, size: 16),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            'يتضمّن $_pendingMatchedCount عمليّة قيد الرفع لهذا العميل',
            style: TextStyle(
                fontSize: 12,
                color: Colors.amber.shade900,
                fontWeight: FontWeight.bold),
          ),
        ),
      ]),
    );
  }

  Widget _staleBanner() {
    final at = _dataFetchedAt;
    final ageStr = at == null ? '' : _ageString(DateTime.now().difference(at));
    return Container(
      width: double.infinity,
      color: Colors.amber.shade700,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(children: [
        const Icon(Icons.cloud_off, color: Colors.white, size: 16),
        const SizedBox(width: 6),
        Expanded(
          child: Text('عرض من الكاش$ageStr — اضغط 🔄 للتحديث',
              style: const TextStyle(color: Colors.white, fontSize: 12)),
        ),
      ]),
    );
  }

  String _ageString(Duration d) {
    if (d.inMinutes < 1) return ' (الآن)';
    if (d.inHours < 1) return ' (قبل ${d.inMinutes} دقيقة)';
    if (d.inDays < 1) return ' (قبل ${d.inHours} ساعة)';
    return ' (قبل ${d.inDays} يوم)';
  }

  Widget _datesBar() {
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: _loading ? null : () => _pickDate(isFrom: true),
              child: InputDecorator(
                decoration: const InputDecoration(
                  labelText: 'من',
                  isDense: true,
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.calendar_today, size: 18),
                ),
                child: Text(_fmtDate(_from)),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: InkWell(
              onTap: _loading ? null : () => _pickDate(isFrom: false),
              child: InputDecorator(
                decoration: const InputDecoration(
                  labelText: 'إلى',
                  isDense: true,
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.event, size: 18),
                ),
                child: Text(_fmtDate(_to)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _summaryCard() {
    final acc = _data!['account'] as Map<String, dynamic>;
    final totals = _data!['totals'] as Map<String, dynamic>;
    final balance = (acc['current_balance'] as num).toDouble();
    final balColor = balance > 0
        ? Colors.red.shade700
        : (balance < 0 ? Colors.green.shade700 : Colors.grey);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      color: Colors.blue.shade50,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('الرصيد الحالي',
                  style: TextStyle(fontSize: 12, color: Colors.black54)),
              Text(
                balance == 0
                    ? '0'
                    : (balance > 0 ? 'عليه ${_fmtMoney(balance)}'
                                   : 'له ${_fmtMoney(-balance)}'),
                style: TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold,
                    color: balColor),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 4, children: [
            _chip('مبيعات', totals['sales'], Colors.blue),
            _chip('مرتجعات', totals['returns'], Colors.orange),
            _chip('إجمالي مدين', totals['debit'], Colors.red),
            _chip('إجمالي دائن', totals['credit'], Colors.green),
          ]),
        ],
      ),
    );
  }

  Widget _chip(String label, dynamic v, MaterialColor color) {
    final n = (v as num?)?.toDouble() ?? 0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.shade50,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.shade200),
      ),
      child: Text('$label: ${_fmtMoney(n)}',
          style: TextStyle(fontSize: 11, color: color.shade900)),
    );
  }

  Widget _body() {
    if (_loading && _data == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text('جاري تحميل كشف الحساب...',
                style: TextStyle(
                    color: Colors.grey.shade600, fontSize: 13)),
          ],
        ),
      );
    }
    if (_error != null && _data == null) {
      // STATE A: No cache for this customer (never synced or db_changed
      // wiped the mirror). Distinct from a sync-error state — we have a
      // helpful nudge and a one-tap sync button instead of generic
      // "retry". Uses SyncService directly so the user doesn't have to
      // back out to the home screen.
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(22),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.cloud_download_outlined,
                    size: 48, color: Colors.amber.shade700),
              ),
              const SizedBox(height: 20),
              Text('لم تُزامن بيانات هذا العميل بعد',
                  style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: Colors.grey.shade800)),
              const SizedBox(height: 8),
              Text(
                'كشف الحساب يحتاج لمزامنة من السيرفر. اضغط الزرّ '
                'وأنت متّصل بالإنترنت.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey.shade600, fontSize: 13),
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: () async {
                  setState(() { _loading = true; _error = null; });
                  try {
                    await SyncService.instance.pullSnapshot();
                    if (!mounted) return;
                    await _load();
                  } catch (e) {
                    if (!mounted) return;
                    setState(() {
                      _loading = false;
                      _error = 'فشل المزامنة: $e';
                    });
                  }
                },
                icon: const Icon(Icons.sync),
                label: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text('مزامنة الآن'),
                ),
              ),
            ],
          ),
        ),
      );
    }
    final movements = ((_data!['movements'] as List?) ?? const [])
        .cast<Map<String, dynamic>>();
    if (movements.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: Colors.grey.shade100,
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.inbox_outlined,
                    size: 48, color: Colors.grey.shade400),
              ),
              const SizedBox(height: 16),
              Text('لا توجد حركات في هذه الفترة',
                  style: TextStyle(
                      fontSize: 15,
                      color: Colors.grey.shade700,
                      fontWeight: FontWeight.w500)),
              const SizedBox(height: 4),
              Text('جرّب فترة أوسع من الفلتر أعلى',
                  style: TextStyle(
                      fontSize: 12, color: Colors.grey.shade500)),
            ],
          ),
        ),
      );
    }
    // ListView.separated on Material 3 + RTL has been observed to
    // collapse to zero-height tiles on Samsung A34 / Android 16
    // (same renderer family as the earlier TextField gray-block bug).
    // ListView.builder with a manual Divider sidesteps it.
    return Column(children: [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        color: Colors.grey.shade100,
        child: Text('عدد الحركات: ${movements.length}',
            style: TextStyle(fontSize: 11, color: Colors.grey.shade700)),
      ),
      Expanded(
        child: ListView.builder(
          itemCount: movements.length,
          itemBuilder: (_, i) => Column(children: [
            _movementTile(movements[i]),
            if (i < movements.length - 1)
              Divider(height: 1, color: Colors.grey.shade300),
          ]),
        ),
      ),
    ]);
  }

  Widget _movementTile(Map<String, dynamic> m) {
    final isReturn = m['is_return'] == true;
    final isPending = m['_is_pending'] == true;
    final debit = (m['debit'] as num?)?.toDouble() ?? 0;
    final credit = (m['credit'] as num?)?.toDouble() ?? 0;
    final operId = (m['oper_id'] as int?) ?? 0;
    final operCodeRaw = m['oper_code'];
    final operCode = operCodeRaw == null ? '' : operCodeRaw.toString();
    final notes = m['notes'] as String?;
    final typeName = (m['type_name'] as String? ?? '').trim();
    // Print enabled for: server-confirmed invoices/returns, OR
    // pending offline-saved invoices/returns (using their body_json).
    final canPrintConfirmed =
        operId > 0 && typeName.startsWith('فاتورة');
    final canPrintPending =
        isPending && (typeName.startsWith('فاتورة'));
    final canPrint = canPrintConfirmed || canPrintPending;
    final amountColor = isReturn
        ? Colors.orange.shade700
        : (debit > 0 ? Colors.red.shade700 : Colors.green.shade700);
    final amountText = debit > 0
        ? '+${_fmtMoney(debit)}'
        : '-${_fmtMoney(credit)}';
    final isPrintingThis = _printingFor == operId && operId > 0;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: isPending
          ? BoxDecoration(
              color: Colors.amber.shade50,
              border: Border(left: BorderSide(
                  color: Colors.amber.shade700, width: 3)),
            )
          : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Text(m['type_name'] as String? ?? '',
                      style: TextStyle(
                          fontSize: 14,
                          color: isReturn ? Colors.orange.shade700 : Colors.black87,
                          fontWeight: FontWeight.w600)),
                  if (isPending) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade100,
                        borderRadius: BorderRadius.circular(3),
                      ),
                      child: Text('قيد الرفع',
                          style: TextStyle(
                              fontSize: 10,
                              color: Colors.amber.shade900,
                              fontWeight: FontWeight.bold)),
                    ),
                  ],
                ]),
                const SizedBox(height: 2),
                Row(children: [
                  Text(_fmtDateInt(m['date_int'] as int? ?? 0),
                      style: const TextStyle(fontSize: 11, color: Colors.black54)),
                  if (operCode.isNotEmpty && !isPending) ...[
                    const SizedBox(width: 8),
                    Text('#$operCode',
                        style: const TextStyle(fontSize: 11, color: Colors.black54)),
                  ],
                  if (_originBadge(operId) != null) _originBadge(operId)!,
                ]),
                if (notes != null && notes.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(notes,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11)),
                  ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(amountText,
                  style: TextStyle(
                      fontSize: 14,
                      color: amountColor, fontWeight: FontWeight.bold)),
              if (canPrint)
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  icon: isPrintingThis
                      ? const SizedBox(
                          width: 16, height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.print_outlined, size: 20),
                  tooltip: 'طباعة',
                  onPressed: isPrintingThis ? null : () {
                    if (canPrintPending) {
                      _printPendingMovement(m);
                    } else {
                      _printInvoice(operId);
                    }
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Print a pending (not-yet-pushed) invoice/return directly from its
  /// body_json — fully offline, since the data is right here on the device.
  Future<void> _printPendingMovement(Map<String, dynamic> m) async {
    try {
      final raw = m['_local_body_json'] as String?;
      if (raw == null) return;
      final body = jsonDecode(raw) as Map<String, dynamic>;
      final type = m['is_return'] == true ? 'return' : 'invoice';
      await PrintService.instance.printInvoice(
        context: context,
        type: type,
        body: body,
        customerName: widget.amName,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذّرت الطباعة: $e')),
      );
    }
  }
}
