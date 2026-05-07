import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../db/local.dart';
import '../services/auth.dart';
import '../services/sync.dart';

/// Offline-first new customer. Inserts a row into the local
/// `customers` table with negative (am_id, acc_id) so the rest of the
/// app can reference the customer immediately (e.g. to attach an
/// invoice). On push confirmation `SyncService` swaps the ids for the
/// real ones and rewrites any pending_ops that pointed at the temp
/// acc_id.
class NewCustomerScreen extends StatefulWidget {
  const NewCustomerScreen({super.key});

  @override
  State<NewCustomerScreen> createState() => _NewCustomerScreenState();
}

class _NewCustomerScreenState extends State<NewCustomerScreen> {
  final _nameCtl = TextEditingController();
  final _telCtl = TextEditingController();
  final _streetCtl = TextEditingController();
  final _noteCtl = TextEditingController();
  final _discCtl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _nameCtl.dispose();
    _telCtl.dispose();
    _streetCtl.dispose();
    _noteCtl.dispose();
    _discCtl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _nameCtl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'اسم العميل مطلوب');
      return;
    }
    setState(() { _busy = true; _error = null; });
    final user = await AuthService.instance.currentUser();
    if (user == null) {
      setState(() { _busy = false; _error = 'لا يوجد مستخدم نشط'; });
      return;
    }

    // Temp negative ids — replaced after server confirms.
    final tempAmId = await LocalDb.instance.nextLocalAmId();
    final tempAccId = tempAmId;  // mirror — keeps customer DAO uniform.

    await LocalDb.instance.insertLocalCustomer(
      amId: tempAmId, accId: tempAccId,
      amName: name, tel: _telCtl.text.trim(),
    );

    final body = <String, dynamic>{
      'name': name,
      if (_telCtl.text.trim().isNotEmpty) 'tel': _telCtl.text.trim(),
      if (_streetCtl.text.trim().isNotEmpty) 'street': _streetCtl.text.trim(),
      if (_noteCtl.text.trim().isNotEmpty) 'note': _noteCtl.text.trim(),
    };
    final disc = double.tryParse(_discCtl.text.replaceAll(',', '.')) ?? 0;
    if (disc > 0) body['default_discount'] = disc;

    final opSeq = await LocalDb.instance.nextOpSeq();
    await LocalDb.instance.insertPendingOp(
      opSeq: opSeq, opType: 'customer',
      userId: user['user_id'] as int,
      body: body,
      affectedAccId: tempAccId,
      delta: 0,  // creating a customer doesn't move money.
    );
    SyncService.instance.pushPending().then((_) {}, onError: (_) {});

    if (!mounted) return;
    setState(() => _busy = false);
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Row(children: [
          Icon(Icons.check_circle, color: Colors.green.shade700),
          const SizedBox(width: 8),
          const Expanded(child: Text('تمّ حفظ العميل')),
        ]),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('الاسم: $name', style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text(
              'سيُسجّل على السيرفر تلقائياً عند توفّر الشبكة. حتى ذلك '
              'الحين يمكنك إنشاء فواتير وسندات قبض باسمه.',
              style: TextStyle(fontSize: 12, color: Colors.black54),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('حسناً'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('عميل جديد')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              TextField(
                controller: _nameCtl,
                decoration: const InputDecoration(
                  labelText: 'اسم العميل *',
                  prefixIcon: Icon(Icons.person_outline),
                  border: OutlineInputBorder(),
                ),
                textInputAction: TextInputAction.next,
                enabled: !_busy,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _telCtl,
                decoration: const InputDecoration(
                  labelText: 'الهاتف',
                  prefixIcon: Icon(Icons.phone_outlined),
                  border: OutlineInputBorder(),
                ),
                keyboardType: TextInputType.phone,
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9+\-\s]')),
                ],
                enabled: !_busy,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _streetCtl,
                decoration: const InputDecoration(
                  labelText: 'العنوان',
                  prefixIcon: Icon(Icons.home_outlined),
                  border: OutlineInputBorder(),
                ),
                enabled: !_busy,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _noteCtl,
                decoration: const InputDecoration(
                  labelText: 'ملاحظات',
                  prefixIcon: Icon(Icons.note_outlined),
                  border: OutlineInputBorder(),
                ),
                maxLength: 200,
                enabled: !_busy,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _discCtl,
                decoration: const InputDecoration(
                  labelText: 'خصم افتراضي على القطعة (اختياري)',
                  prefixIcon: Icon(Icons.percent),
                  border: OutlineInputBorder(),
                ),
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                ],
                enabled: !_busy,
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.red.shade50,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(_error!,
                      style: TextStyle(color: Colors.red.shade800)),
                ),
              ],
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: _busy ? null : _save,
                  icon: _busy
                      ? const SizedBox(
                          width: 18, height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.check),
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
}
