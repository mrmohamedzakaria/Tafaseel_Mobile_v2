import 'dart:developer' as dev;

import 'package:flutter/material.dart';

import '../db/local.dart';
import '../screens/pdf_preview_screen.dart';
import 'native_pdf_service.dart';

/// Print service — **Native Android PdfDocument** path.
///
/// PDFs are composed by Kotlin code (`PdfNativeBridge.kt`) using the
/// platform's built-in `android.graphics.pdf.PdfDocument`. No
/// `dart_pdf`, no `printing.convertHtml`, no Print framework, no
/// server round-trip — everything works offline, instantly.
///
/// Pending invoices print just like confirmed ones; the only
/// difference is the oper-number block shows "— محلّيّة —" until the
/// op is pushed and gets a real `server_oper_id`.
class PrintService {
  PrintService._();
  static final PrintService instance = PrintService._();

  Future<void> printInvoice({
    required BuildContext context,
    required String type, // 'invoice' | 'return'
    required Map<String, dynamic> body,
    int? serverOperId,
    String? customerName,
    String? createdByName,
    VoidCallback? onPrinted,
  }) async {
    final header = (body['header'] as Map?) ?? const {};
    final amName = customerName ??
        (header['am_name'] as String?) ?? '';
    final isReturn = type == 'return';

    // Build the bytesFuture eagerly but DON'T await it before pushing
    // the screen. The resolver may need a 30s network timeout when
    // offline; if we awaited here the user would tap "Print" and see
    // nothing happen for half a minute. By passing a Future to the
    // preview screen, the screen opens instantly and shows its own
    // loading state until the bytes arrive (or fail).
    final accId = (header['basic_acc_id'] as int?) ??
                  (header['acc_id'] as int?);

    final bytesFuture = (() async {
      // Pull customer extras at print time.
      Map<String, Object?>? customer;
      if (accId != null) {
        customer = await LocalDb.instance.customerByAccId(accId);
      }
      // Resolve real lines (mirror → cache → server fallback).
      final resolvedBody = await _resolveInvoiceBody(body, serverOperId);
      return NativePdfService.instance.buildInvoicePdf(
        body: resolvedBody,
        customerName: amName,
        isReturn: isReturn,
        serverOperId: serverOperId,
        customerPhone: (customer?['tel'] as String?)?.trim(),
        customerCode: customer?['am_code'] as int?,
        customerBalance: (customer?['balance'] as num?)?.toDouble(),
      );
    })().catchError((e, st) {
      dev.log('printInvoice error: $e',
          error: e, stackTrace: st, name: 'tafaseel');
      throw 'فشل تحضير الفاتورة: $e';
    });

    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PdfPreviewScreen(
        bytesFuture: bytesFuture,
        title: isReturn ? 'فاتورة مرتجع' : 'فاتورة بيع',
        fileName: 'invoice_${serverOperId ??
            DateTime.now().millisecondsSinceEpoch}.pdf',
      ),
    ));
    onPrinted?.call();
  }

  Future<void> printStatement({
    required BuildContext context,
    required Map<String, dynamic> data,
    required String customerName,
    required DateTime from,
    required DateTime to,
    VoidCallback? onPrinted,
  }) async {
    final accId = (data['account'] as Map?)?['acc_id'] as int?;

    // Same instant-screen pattern — push first, work in the Future.
    final bytesFuture = (() async {
      Map<String, Object?>? customer;
      if (accId != null) {
        customer = await LocalDb.instance.customerByAccId(accId);
      }
      return NativePdfService.instance.buildStatementPdf(
        data: data,
        customerName: customerName,
        from: from, to: to,
        customerPhone: (customer?['tel'] as String?)?.trim(),
        customerCode: customer?['am_code'] as int?,
      );
    })().catchError((e, st) {
      dev.log('printStatement error: $e',
          error: e, stackTrace: st, name: 'tafaseel');
      throw 'فشل تحضير الكشف: $e';
    });

    final fromInt = from.year * 10000 + from.month * 100 + from.day;
    final toInt   = to.year   * 10000 + to.month   * 100 + to.day;

    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PdfPreviewScreen(
        bytesFuture: bytesFuture,
        title: 'كشف حساب — $customerName',
        fileName: 'statement_${accId ?? 0}_${fromInt}_$toInt.pdf',
      ),
    ));
    onPrinted?.call();
  }

  /// Compatibility shim — same as printInvoice with empty body.
  Future<void> quickPrintInvoice({
    required BuildContext context,
    required int serverOperId,
    VoidCallback? onPrinted,
  }) async {
    await printInvoice(
      context: context,
      type: 'invoice',
      body: const {},
      serverOperId: serverOperId,
      onPrinted: onPrinted,
    );
  }

  /// Build + open a sanad qabd (cash collection voucher) PDF preview.
  ///
  /// Same instant-screen pattern as `printInvoice` — the bytesFuture
  /// is built without awaiting so the preview screen opens immediately
  /// and shows its own loading indicator until the bytes arrive.
  ///
  /// [serverOperId] is null for offline-only sanads — the receipt
  /// number then renders as "— محلّيّة —" until the push lands.
  Future<void> printSanad({
    required BuildContext context,
    required double amount,
    required String customerName,
    int? customerAccId,
    int? serverOperId,
    int? intDate,
    String? notes,
    double? balanceBefore,
    double? balanceAfter,
    VoidCallback? onPrinted,
  }) async {
    final bytesFuture = (() async {
      Map<String, Object?>? customer;
      if (customerAccId != null) {
        customer = await LocalDb.instance.customerByAccId(customerAccId);
      }
      return NativePdfService.instance.buildSanadPdf(
        amount: amount,
        customerName: customerName,
        customerCode: customer?['am_code'] as int?,
        serverOperId: serverOperId,
        intDate: intDate,
        notes: notes,
        balanceBefore: balanceBefore,
        balanceAfter: balanceAfter,
      );
    })().catchError((e, st) {
      dev.log('printSanad error: $e',
          error: e, stackTrace: st, name: 'tafaseel');
      throw 'فشل تحضير سند القبض: $e';
    });

    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PdfPreviewScreen(
        bytesFuture: bytesFuture,
        title: 'سند قبض',
        fileName: 'sanad_${serverOperId ??
            DateTime.now().millisecondsSinceEpoch}.pdf',
      ),
    ));
    onPrinted?.call();
  }

  /// If the caller-supplied `body` is missing real line items (typical
  /// when printing from the statement screen, where we only kept a
  /// summary movement), look them up. Cache-first, then server.
  /// Falls back to the original synthesized body if no real data is
  /// available (offline + no cache).
  Future<Map<String, dynamic>> _resolveInvoiceBody(
    Map<String, dynamic> body, int? serverOperId,
  ) async {
    if (serverOperId == null) return body;

    final lines = (body['lines'] as List?) ?? const [];
    final hasRealLines = lines.any((l) {
      if (l is! Map) return false;
      final id = l['item_id'];
      return id is int && id != 0;
    });
    if (hasRealLines) return body;

    // Mirror tables are the canonical source — populated by every
    // `/sync/snapshot` pull. They contain every invoice in the
    // snapshot window with full lines + totals. No API call, no
    // network dependency, fully offline.
    final mirroredHeader = await LocalDb.instance.getInvoice(serverOperId);
    final mirroredLines = await LocalDb.instance.getInvoiceLines(serverOperId);
    Map<String, dynamic>? data;
    if (mirroredHeader != null && mirroredLines.isNotEmpty) {
      dev.log('[print] invoice $serverOperId — mirror hit '
              '(${mirroredLines.length} lines)', name: 'tafaseel');
      data = _mirrorToInvoiceData(mirroredHeader, mirroredLines);
    } else {
      dev.log('[print] invoice $serverOperId — mirror miss, '
              'rendering with summary only (older than snapshot window)',
          name: 'tafaseel');
    }

    if (data == null) return body;  // offline + uncached: keep synthesized

    // Merge real header + lines into the body, preserving the bits
    // the caller filled (e.g. notes, am_name). Also propagate the
    // server-computed balance facts (balance_before / balance_after)
    // so the totals card shows accurate "السابق" even when later
    // movements have changed the customer's current balance.
    final merged = <String, dynamic>{
      ...body,
      'header': {
        ...(body['header'] as Map?)?.cast<String, dynamic>() ?? const {},
        if (data['int_oper_date'] != null)
          'int_oper_date': data['int_oper_date'],
        if (data['int_oper_due_date'] != null)
          'int_oper_due_date': data['int_oper_due_date'],
        if (data['oper_disc_value'] != null)
          'oper_disc_value': data['oper_disc_value'],
        if (data['notes'] != null) 'notes': data['notes'],
        if (data['am_name'] != null) 'am_name': data['am_name'],
        if (data['basic_acc_id'] != null)
          'basic_acc_id': data['basic_acc_id'],
        if (data['balance_before'] != null)
          'balance_before': data['balance_before'],
        if (data['balance_after'] != null)
          'balance_after': data['balance_after'],
      },
      'lines': data['lines'],
    };
    return merged;
  }

  /// Translate the mirror rows (`invoices` row + `invoice_lines` rows
  /// from sqflite) into the same shape `ApiClient.invoiceData` returns,
  /// so the rest of the merge pipeline doesn't care where the data
  /// came from.
  Map<String, dynamic> _mirrorToInvoiceData(
    Map<String, Object?> header,
    List<Map<String, Object?>> lines,
  ) {
    return {
      'oper_id':           header['oper_id'],
      'oper_code':         header['oper_code'],
      'section_type_no':   header['section_type_no'],
      'is_return':         header['section_type_no'] == 2,
      'int_oper_date':     header['int_oper_date'],
      'int_oper_due_date': header['int_oper_due_date'],
      'oper_value':        header['oper_value'],
      'oper_disc_value':   header['oper_disc_value'],
      'oper_net_value':    header['oper_net_value'],
      'notes':             header['notes'],
      'basic_acc_id':      header['basic_acc_id'],
      'am_name':           header['am_name'],
      // `balance_before` / `balance_after` aren't in the mirror tables
      // (they're computed at print time on the server side). The
      // resolver stays compatible: it'll do its own balance lookup or
      // fall back to subtracting net from the customer's current
      // balance.
      'lines': lines.map((l) => {
        'item_id':       l['item_id'],
        'item_name':     l['item_name'],
        'item_code':     l['item_code'],
        'unit_id':       l['unit_id'],
        'unit_data_id':  l['unit_data_id'],
        'unit_name':     l['unit_name'],
        'unit_convert':  l['unit_convert'],
        'qty':           l['fat_qty'],
        'price':         l['fat_price'],
        'fat_value':     l['fat_value'],
        'fat_net_value': l['fat_net_value'],
      }).toList(),
    };
  }
}
