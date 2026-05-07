import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../db/local.dart';
import '../services/print_service.dart';
import '../services/sync.dart';

/// Reads pending_ops and renders one row per non-confirmed op. The
/// user can manually retry (forces a push regardless of timer) or
/// delete a row (e.g. a permanently-failed validation that they don't
/// want to fix). Confirmed rows are hidden — they're already in the
/// server and showing them would just be noise.
class PendingOpsScreen extends StatefulWidget {
  const PendingOpsScreen({super.key});

  @override
  State<PendingOpsScreen> createState() => _PendingOpsScreenState();
}

class _PendingOpsScreenState extends State<PendingOpsScreen> {
  List<Map<String, Object?>> _rows = const [];
  StreamSubscription<SyncEvent>? _sub;
  bool _retrying = false;

  @override
  void initState() {
    super.initState();
    _load();
    _sub = SyncService.instance.changes.listen((_) {
      if (mounted) _load();
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final rows = await LocalDb.instance.listAllPending();
    if (!mounted) return;
    setState(() => _rows = rows);
  }

  Future<void> _retryAll() async {
    if (_retrying) return;
    setState(() => _retrying = true);
    try {
      final r = await SyncService.instance.pushPending();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            'تمّ: ${r.ok} | فشل: ${r.failed} | إعادة لاحقاً: ${r.retried}'),
        duration: const Duration(seconds: 2),
      ));
    } finally {
      if (mounted) {
        setState(() => _retrying = false);
        await _load();
      }
    }
  }

  Future<void> _delete(Map<String, Object?> r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('حذف العمليّة؟'),
        content: const Text(
            'حذف هذه العمليّة من قائمة الانتظار. لن تُرفع للسيرفر. '
            'إن كانت قد رُفعت لكن فشل التأكيد، قد تظهر مرّة واحدة على السيرفر.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('إلغاء')),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('حذف')),
        ],
      ),
    );
    if (ok != true) return;
    final opSeq = r['op_seq'] as int?;
    final opType = r['op_type'] as String?;
    await LocalDb.instance.deletePendingOp(r['op_id'] as int);
    // Also clean the local invoice mirror if this was an invoice/return.
    if (opSeq != null &&
        (opType == 'invoice' || opType == 'return')) {
      await LocalDb.instance.deleteLocalInvoice(-opSeq);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('قائمة الرفع'),
          actions: [
            IconButton(
              icon: _retrying
                  ? const SizedBox(
                      width: 18, height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.cloud_upload),
              tooltip: 'إعادة محاولة',
              onPressed: _retrying ? null : _retryAll,
            ),
          ],
        ),
        body: _rows.isEmpty
            ? _empty()
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView.separated(
                  itemCount: _rows.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) => _row(_rows[i]),
                ),
              ),
      ),
    );
  }

  Widget _empty() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.cloud_done_outlined, size: 64,
                color: Colors.green.shade300),
            const SizedBox(height: 16),
            const Text('لا يوجد سجلّ بانتظار الرفع',
                style: TextStyle(fontSize: 16)),
            const SizedBox(height: 8),
            Text('كلّ الفواتير والسندات والعملاء تمّ رفعهم بنجاح',
                style: TextStyle(color: Colors.grey.shade600, fontSize: 12)),
          ],
        ),
      ),
    );
  }

  Future<void> _printOp(Map<String, Object?> r) async {
    final type = r['op_type'] as String;
    if (type != 'invoice' && type != 'return') return;
    try {
      final body = jsonDecode(r['body_json'] as String) as Map<String, dynamic>;
      await PrintService.instance.printInvoice(
        context: context,
        type: type,
        body: body,
        serverOperId: r['server_oper_id'] as int?,
        customerName: ((body['header'] as Map?)?['am_name'] as String?) ?? '',
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذّرت الطباعة: $e')),
      );
    }
  }

  Widget _row(Map<String, Object?> r) {
    final type = r['op_type'] as String;
    final status = r['status'] as String;
    final delta = (r['delta_amount'] as num?)?.toDouble() ?? 0;
    final error = r['error_text'] as String?;
    final body = _summarize(type, r['body_json'] as String);
    final canPrint = (type == 'invoice' || type == 'return');

    final typeIcon = switch (type) {
      'invoice' => Icons.receipt_long_outlined,
      'return' => Icons.assignment_return_outlined,
      'collection' => Icons.payments_outlined,
      'customer' => Icons.person_add_outlined,
      _ => Icons.cloud_outlined,
    };
    final typeLabel = switch (type) {
      'invoice' => 'فاتورة',
      'return' => 'مرتجع',
      'collection' => 'سند قبض',
      'customer' => 'عميل جديد',
      _ => type,
    };

    final (statusColor, statusLabel) = switch (status) {
      'pending' => (Colors.amber, 'قيد الرفع'),
      'sent' => (Colors.blue, 'قيد الإرسال'),
      'failed' => (Colors.red, 'فشل'),
      _ => (Colors.grey, status),
    };

    return ListTile(
      leading: Icon(typeIcon, color: Colors.blue.shade700),
      title: Text(typeLabel),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(body, maxLines: 2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 2),
          Row(children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(statusLabel,
                  style: TextStyle(fontSize: 11, color: statusColor)),
            ),
            const SizedBox(width: 6),
            if (delta != 0)
              Text(
                delta > 0
                    ? '+${delta.toStringAsFixed(2)}'
                    : delta.toStringAsFixed(2),
                style: TextStyle(
                  fontSize: 11,
                  color: delta > 0 ? Colors.red.shade700 : Colors.green.shade700,
                ),
              ),
          ]),
          if (error != null && error.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(error,
                maxLines: 2, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: Colors.red.shade700)),
          ],
        ],
      ),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (canPrint)
          IconButton(
            icon: const Icon(Icons.print_outlined),
            tooltip: 'طباعة',
            onPressed: () => _printOp(r),
          ),
        IconButton(
          icon: const Icon(Icons.delete_outline),
          onPressed: () => _delete(r),
        ),
      ]),
    );
  }

  String _summarize(String type, String bodyJson) {
    try {
      final body = jsonDecode(bodyJson) as Map<String, dynamic>;
      switch (type) {
        case 'collection':
          return 'تحصيل ${body['amount']} — ${body['am_name'] ?? body['basic_acc_id']}';
        case 'customer':
          return body['name'] as String? ?? '?';
        case 'invoice':
        case 'return':
          final h = body['header'] as Map<String, dynamic>?;
          final lines = body['lines'] as List?;
          return '${h?['am_name'] ?? h?['basic_acc_id']} — ${lines?.length ?? 0} بنود';
        default:
          return bodyJson;
      }
    } catch (_) {
      return bodyJson;
    }
  }
}
