import 'dart:convert';
import 'dart:developer' as dev;

import 'package:flutter/services.dart';

import '../db/local.dart';

/// Bridge to the Kotlin-side `PdfNativeBridge`. Composes an invoice or
/// statement payload as JSON, hands it to native code, and receives PDF
/// bytes back. No `dart_pdf`, no WebView, no Android Print framework.
///
/// Channel: `tafaseel/pdf_native`
/// Methods:
///   * `buildInvoicePdf(payload: String)` → `ByteArray`
///   * `buildStatementPdf(payload: String)` → `ByteArray`
class NativePdfService {
  NativePdfService._();
  static final NativePdfService instance = NativePdfService._();

  static const _channel = MethodChannel('tafaseel/pdf_native');

  Future<Uint8List> buildInvoicePdf({
    required Map<String, dynamic> body,
    required String customerName,
    required bool isReturn,
    int? serverOperId,
    String? customerPhone,
    int? customerCode,
    double? customerBalance,
  }) async {
    final header = (body['header'] as Map?) ?? const {};
    final lines = ((body['lines'] as List?) ?? const [])
        .cast<Map<String, dynamic>>();
    final intDate = (header['int_oper_date'] as int?) ?? 0;
    final intDueDate = (header['int_oper_due_date'] as int?) ?? 0;
    final notes = ((header['notes'] as String?) ?? '').trim();
    final disc = (header['oper_disc_value'] as num?)?.toDouble() ?? 0;

    var gross = 0.0;
    var totalQty = 0.0;
    var totalLineDisc = 0.0;
    final outLines = <Map<String, dynamic>>[];
    for (final l in lines) {
      final qty = (l['qty'] as num?)?.toDouble() ?? 0;
      final price = (l['price'] as num?)?.toDouble() ?? 0;
      // Server's invoice_data returns `fat_value` (line gross) and
      // `fat_net_value` (line net after discount). Prefer those for
      // accuracy when available; fall back to qty * price.
      final fatValue = (l['fat_value'] as num?)?.toDouble();
      final fatNet = (l['fat_net_value'] as num?)?.toDouble();
      final lineTotal = fatValue ?? (qty * price);
      final fatDisc = (l['fat_disc_value'] as num?)?.toDouble() ?? 0;
      final fatDiscPer = (l['fat_disc_per'] as num?)?.toDouble() ?? 0;
      final fatNetPrice = (l['fat_net_price'] as num?)?.toDouble();
      gross += lineTotal;
      totalLineDisc += fatDisc;
      totalQty += qty;
      final unit = ((l['unit_name'] as String?) ?? '').trim();
      final notes = ((l['notes'] as String?) ?? '').trim();
      outLines.add({
        'name': ((l['item_name'] as String?) ?? '').trim(),
        'code': ((l['item_code'] as String?) ?? '').trim(),
        'unit': unit,
        'qty': qty,
        'price': price,
        'disc_value': fatDisc,
        'disc_per': fatDiscPer,
        if (fatNetPrice != null) 'net_price': fatNetPrice,
        'line_total': lineTotal,
        if (fatNet != null) 'line_net': fatNet,
        if (notes.isNotEmpty) 'notes': notes,
      });
    }
    final net = (gross - disc).clamp(0, double.infinity).toDouble();
    final docTitle = isReturn
        ? 'فاتورة مرتجع آجل'
        : (intDueDate > 0 ? 'فاتورة بيع آجل' : 'فاتورة بيع نقدي');

    // Prefer server-computed balance facts (via `get_balance_befor_for_acc`
    // SP) when available — these stay accurate even if the customer
    // has had later operations posted. Fall back to subtracting net
    // from the cached current_balance for newly-saved offline invoices
    // where the server hasn't yet computed anything.
    final balBefore = (header['balance_before'] as num?)?.toDouble();
    final balAfter  = (header['balance_after']  as num?)?.toDouble();
    final hasBalance = balBefore != null || customerBalance != null;
    final prevBalance = balBefore ??
        (customerBalance != null
            ? customerBalance - (isReturn ? -net : net)
            : null);
    final newBalance = balAfter ?? customerBalance;

    // Pull synced branding + invoice settings from local DB. Falls back
    // to baked-in Tafaseel defaults on first run so the PDF still
    // renders before any /sync/snapshot has completed.
    final branding = await LocalDb.instance.getBranding();
    final invSet   = await LocalDb.instance.getInvoiceSettings();

    final payload = {
      'is_return': isReturn,
      'company': {
        'name':    branding['company_name'] ?? '',
        'address': branding['address']      ?? '',
        'phone':   branding['phone']        ?? '',
        'fax':     branding['fax']          ?? '',
        'email':   branding['email']        ?? '',
        'tax_id':  branding['tax_id']       ?? '',
      },
      'header': {
        'doc_title': docTitle,
        'oper_code': serverOperId != null
            ? serverOperId.toString().padLeft(7, '0')
            : '— محلّيّة —',
        'date_iso': _fmtIntDateIso(intDate),
        // Due date — STRICTLY only when greater than the invoice date.
        // The ERP fills `int_oper_due_date == int_oper_date` for cash
        // receipts (and occasionally backdates it), so showing those
        // values clutters the PDF without adding info. Match the web
        // rule and never emit the field unless dueDate > date.
        'due_date_iso': (intDueDate > intDate)
            ? _fmtIntDateIso(intDueDate) : '',
        // Extra meta the web invoice info-bar exposes — Kotlin renders
        // them when the corresponding `show.*` flag is set.
        'user_name':  ((header['created_user_name'] as String?) ?? '').trim(),
        'warehouse':  ((header['stor_name']         as String?) ?? '').trim(),
      },
      'customer': {
        'name': customerName,
        'code': customerCode?.toString() ?? '',
        'phone': customerPhone ?? '',
      },
      'lines': outLines,
      'totals': {
        'gross': gross,
        'discount': disc,
        // Aggregated line-level discount — separate from the header-level
        // `discount` which is the invoice-wide knock-down. The web shows
        // both when both are non-zero.
        'lines_discount':   totalLineDisc,
        // Surcharge / tax — keys mirror the ERP's `myoper_head` columns.
        'surcharge':        (header['oper_add_value'] as num?)?.toDouble() ?? 0,
        'tax':              (header['tax_value']      as num?)?.toDouble() ?? 0,
        'net_with_tax':     (header['oper_net_value_with_tax'] as num?)?.toDouble() ?? net,
        'net': net,
        'item_count': lines.length,
        'total_qty': totalQty,
        if (hasBalance) 'previous': prevBalance,
        if (hasBalance) 'new_balance': newBalance,
      },
      'notes': notes,
      // Web settings forwarded so Kotlin can pick up colours, labels,
      // visibility flags, etc. without us having to enumerate every
      // knob here. Kotlin treats unknown keys as no-ops.
      'settings': invSet,
    };

    final sw = Stopwatch()..start();
    final bytes = await _channel.invokeMethod<Uint8List>(
      'buildInvoicePdf',
      {'payload': jsonEncode(payload)},
    );
    sw.stop();
    if (bytes == null) {
      throw Exception('Native PDF builder returned null');
    }
    dev.log('[native_pdf] invoice ${bytes.length} bytes '
            'in ${sw.elapsedMilliseconds}ms', name: 'tafaseel');
    return bytes;
  }

  Future<Uint8List> buildStatementPdf({
    required Map<String, dynamic> data,
    required String customerName,
    required DateTime from,
    required DateTime to,
    String? customerPhone,
    int? customerCode,
  }) async {
    final account = (data['account'] as Map?) ?? const {};
    final movements = ((data['movements'] as List?) ?? const [])
        .cast<Map<String, dynamic>>();
    final totals = (data['totals'] as Map?) ?? const {};

    final outMovements = movements.map((m) => {
      'date_int': m['date_int'],
      'date_iso': _fmtIntDateIso((m['date_int'] as int?) ?? 0),
      'oper_code': (m['oper_code'] ?? '').toString(),
      'type_name': ((m['type_name'] as String?) ?? '').trim(),
      'debit': (m['debit'] as num?)?.toDouble() ?? 0,
      'credit': (m['credit'] as num?)?.toDouble() ?? 0,
      'notes': ((m['notes'] as String?) ?? '').trim(),
      'is_return': m['is_return'] == true,
      '_is_pending': m['_is_pending'] == true,
    }).toList();

    // Same pattern as invoice: pull synced branding + statement
    // settings, fall back to defaults.
    final branding = await LocalDb.instance.getBranding();
    final stmtSet  = await LocalDb.instance.getStatementSettings();

    // Compute sales/returns QTY totals locally from invoices+invoice_lines
    // (mirror tables synced from server). The web's `qty_summary` block
    // shows these alongside the money totals; the mobile statement was
    // missing them entirely. Date range matches the statement period.
    final accId = (account['acc_id'] as int?) ?? 0;
    final fromInt = from.year * 10000 + from.month * 100 + from.day;
    final toInt   = to.year   * 10000 + to.month   * 100 + to.day;
    final qtyTotals = (accId > 0)
        ? await LocalDb.instance.sumQtyForCustomer(
            accId: accId, dateFrom: fromInt, dateTo: toInt,
          )
        : <String, double>{};

    final payload = {
      'company': {
        'name':    branding['company_name'] ?? '',
        'address': branding['address']      ?? '',
        'phone':   branding['phone']        ?? '',
        'fax':     branding['fax']          ?? '',
        'email':   branding['email']        ?? '',
        'tax_id':  branding['tax_id']       ?? '',
      },
      'period': {
        'from': _fmtDate(from),
        'to': _fmtDate(to),
      },
      'customer': {
        'name': customerName,
        'code': customerCode?.toString() ?? '',
        'phone': customerPhone ?? '',
      },
      'account': {
        'acc_id': account['acc_id'],
        'current_balance':
            (account['current_balance'] as num?)?.toDouble() ?? 0,
        'start_balance':
            (account['start_balance'] as num?)?.toDouble() ?? 0,
      },
      'totals': {
        'sales':       (totals['sales']   as num?)?.toDouble() ?? 0,
        'returns':     (totals['returns'] as num?)?.toDouble() ?? 0,
        'debit':       (totals['debit']   as num?)?.toDouble() ?? 0,
        'credit':      (totals['credit']  as num?)?.toDouble() ?? 0,
        'sales_qty':   qtyTotals['sales_qty']   ?? 0.0,
        'returns_qty': qtyTotals['returns_qty'] ?? 0.0,
      },
      'movements': outMovements,
      'settings': stmtSet,
    };

    final sw = Stopwatch()..start();
    final bytes = await _channel.invokeMethod<Uint8List>(
      'buildStatementPdf',
      {'payload': jsonEncode(payload)},
    );
    sw.stop();
    if (bytes == null) {
      throw Exception('Native PDF builder returned null');
    }
    dev.log('[native_pdf] statement ${bytes.length} bytes '
            'in ${sw.elapsedMilliseconds}ms', name: 'tafaseel');
    return bytes;
  }

  /// Build a sanad qabd (cash collection voucher) PDF.
  ///
  /// Sanads are simpler than invoices — no items, no totals — so the
  /// payload is small. The Kotlin side renders title pill, info card
  /// (customer + receipt no. + date), big amount banner with Arabic
  /// words, optional notes, and signature lines.
  Future<Uint8List> buildSanadPdf({
    required double amount,
    required String customerName,
    int? customerCode,
    int? serverOperId,
    int? intDate,
    String? notes,
    double? balanceBefore,
    double? balanceAfter,
  }) async {
    final branding = await LocalDb.instance.getBranding();
    final invSet   = await LocalDb.instance.getInvoiceSettings();

    final dateIso = _fmtIntDateIso(
        intDate ?? _intToday());

    final payload = {
      'company': {
        'name':    branding['company_name'] ?? '',
        'address': branding['address']      ?? '',
        'phone':   branding['phone']        ?? '',
        'fax':     branding['fax']          ?? '',
        'email':   branding['email']        ?? '',
        'tax_id':  branding['tax_id']       ?? '',
      },
      'header': {
        'oper_code': serverOperId?.toString() ?? '— محلّيّة —',
        'date_iso': dateIso,
      },
      'customer': {
        'name': customerName,
        'code': customerCode?.toString() ?? '',
      },
      'amount': amount,
      if (balanceBefore != null) 'balance_before': balanceBefore,
      if (balanceAfter  != null) 'balance_after':  balanceAfter,
      if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
      // Reuse invoice settings for branding flags (logo, company_name etc).
      // The Kotlin sanad renderer reads only the company-header showFlag
      // keys; the rest are ignored.
      'settings': invSet,
    };

    final sw = Stopwatch()..start();
    final bytes = await _channel.invokeMethod<Uint8List>(
      'buildSanadPdf',
      {'payload': jsonEncode(payload)},
    );
    sw.stop();
    if (bytes == null) {
      throw Exception('Native PDF builder returned null');
    }
    dev.log('[native_pdf] sanad ${bytes.length} bytes '
            'in ${sw.elapsedMilliseconds}ms', name: 'tafaseel');
    return bytes;
  }

  int _intToday() {
    final now = DateTime.now();
    return now.year * 10000 + now.month * 100 + now.day;
  }

  // ── helpers ────────────────────────────────────────────────────

  String _fmtIntDateIso(int yyyymmdd) {
    if (yyyymmdd <= 0) return '-';
    final y = yyyymmdd ~/ 10000;
    final m = (yyyymmdd ~/ 100) % 100;
    final d = yyyymmdd % 100;
    return '$y-${m.toString().padLeft(2, '0')}-'
           '${d.toString().padLeft(2, '0')}';
  }

  String _fmtDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/'
      '${d.month.toString().padLeft(2, '0')}/${d.year}';
}
