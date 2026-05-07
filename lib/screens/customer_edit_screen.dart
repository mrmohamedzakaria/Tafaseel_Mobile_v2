import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../db/local.dart';
import '../services/auth.dart';
import '../services/sync.dart';

/// Edit an existing customer's name / phone / discount profile.
/// Mirrors the web's `/customer/<id>/edit` form, but trimmed to the
/// fields a field operator typically changes (the rest stay on web).
///
/// Save flow:
///   1. Local optimistic update — customers + customer_defaults rows
///      are patched immediately so the UI reflects the change without
///      a round-trip.
///   2. A `customer_edit` pending_op is enqueued; SyncService pushes
///      it to /api/mobile/v1/ops/customer_edit on next network.
///   3. Idempotency on (device_uuid, op_seq) means duplicate pushes
///      collapse safely on the server.
class CustomerEditScreen extends StatefulWidget {
  final int amId;
  final int accId;
  final String currentName;
  final String? currentTel;
  final double currentDiscount;
  final String currentDiscountMode; // 'immediate' | 'periodic'

  const CustomerEditScreen({
    super.key,
    required this.amId,
    required this.accId,
    required this.currentName,
    this.currentTel,
    this.currentDiscount = 0,
    this.currentDiscountMode = 'immediate',
  });

  @override
  State<CustomerEditScreen> createState() => _CustomerEditScreenState();
}

class _CustomerEditScreenState extends State<CustomerEditScreen> {
  late final TextEditingController _nameCtl;
  late final TextEditingController _telCtl;
  late final TextEditingController _discCtl;
  late String _mode;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _nameCtl = TextEditingController(text: widget.currentName);
    _telCtl  = TextEditingController(text: widget.currentTel ?? '');
    _discCtl = TextEditingController(
        text: widget.currentDiscount > 0
            ? widget.currentDiscount.toStringAsFixed(2)
            : '');
    _mode = widget.currentDiscountMode == 'periodic' ? 'periodic' : 'immediate';
  }

  @override
  void dispose() {
    _nameCtl.dispose();
    _telCtl.dispose();
    _discCtl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _nameCtl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'الاسم مطلوب');
      return;
    }
    setState(() { _busy = true; _error = null; });
    final user = await AuthService.instance.currentUser();
    if (user == null) {
      setState(() { _busy = false; _error = 'لا يوجد مستخدم نشط'; });
      return;
    }
    final tel = _telCtl.text.trim();
    final disc =
        double.tryParse(_discCtl.text.replaceAll(',', '.')) ?? 0;

    try {
      // 1. Optimistic local patch — name + tel on customers row,
      // rate + mode on customer_defaults. The home + detail screens
      // re-read both on next _loadCached() so the change is visible
      // immediately even before the push lands.
      await LocalDb.instance.patchCustomerLocal(
        amId: widget.amId,
        name: name,
        tel: tel.isEmpty ? null : tel,
      );
      await LocalDb.instance.upsertCustomerDefaultLocal(
        amId: widget.amId,
        rate: disc,
        mode: _mode,
      );

      // 2. Enqueue the pending op for the server to apply.
      final body = <String, dynamic>{
        'am_id': widget.amId,
        'name': name,
        if (tel.isNotEmpty) 'tel': tel,
        'default_discount': disc,
        'discount_mode': _mode,
      };
      final opSeq = await LocalDb.instance.nextOpSeq();
      await LocalDb.instance.insertPendingOp(
        opSeq: opSeq,
        opType: 'customer_edit',
        userId: user['user_id'] as int,
        body: body,
        // No balance impact — leave affected_acc_id null + delta=0 so
        // the home overlay doesn't double-count.
        affectedAccId: widget.accId,
        delta: 0,
      );
      // 3. Best-effort push.
      SyncService.instance.pushPending().then((_) {}, onError: (_) {});

      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() { _busy = false; _error = 'تعذّر الحفظ: $e'; });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('تعديل بيانات العميل')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              TextField(
                controller: _nameCtl,
                decoration: const InputDecoration(
                  labelText: 'اسم العميل',
                  prefixIcon: Icon(Icons.person_outline),
                ),
                enabled: !_busy,
                textInputAction: TextInputAction.next,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _telCtl,
                decoration: const InputDecoration(
                  labelText: 'رقم الهاتف (اختياري)',
                  prefixIcon: Icon(Icons.phone_outlined),
                ),
                keyboardType: TextInputType.phone,
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9+\-() ]')),
                ],
                enabled: !_busy,
              ),
              const SizedBox(height: 18),
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Text(
                  'الخصم الافتراضي',
                  style: TextStyle(
                      fontSize: 12,
                      color: Colors.grey.shade700,
                      fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _discCtl,
                decoration: const InputDecoration(
                  labelText: 'الخصم لكل قطعة',
                  hintText: 'مثلاً 10.00',
                  prefixIcon: Icon(Icons.payments_outlined),
                  suffixText: 'جنيه',
                ),
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                ],
                enabled: !_busy,
              ),
              const SizedBox(height: 12),
              _modeSelector(),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.red.shade50,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(children: [
                    Icon(Icons.error_outline,
                        size: 18, color: Colors.red.shade700),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_error!,
                          style: TextStyle(color: Colors.red.shade800)),
                    ),
                  ]),
                ),
              ],
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _save,
                  icon: _busy
                      ? const SizedBox(
                          width: 18, height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.save),
                  label: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(_busy ? 'جاري الحفظ...' : 'حفظ',
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _modeSelector() {
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: Colors.grey.shade300),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: [
          RadioListTile<String>(
            title: const Text('خصم أوّل بأوّل',
                style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text(
                'يُطبَّق الخصم على كل فاتورة لحظة إنشائها',
                style: TextStyle(fontSize: 11)),
            value: 'immediate',
            groupValue: _mode,
            onChanged: _busy ? null : (v) => setState(() => _mode = v!),
          ),
          Divider(height: 1, color: Colors.grey.shade200),
          RadioListTile<String>(
            title: const Text('خصم دوري',
                style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text(
                'لا يُطبَّق على الفاتورة — يُسوّى لاحقاً بسند خصم مسموح به',
                style: TextStyle(fontSize: 11)),
            value: 'periodic',
            groupValue: _mode,
            onChanged: _busy ? null : (v) => setState(() => _mode = v!),
          ),
        ],
      ),
    );
  }
}
