import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../db/local.dart';
import '../services/auth.dart';
import '../services/print_service.dart';
import '../services/sync.dart';

/// Offline-first cash receipt entry. Saves to local pending_ops
/// immediately and returns to the caller; the SyncService push engine
/// drains the row to the server on next network availability.
class NewCollectionScreen extends StatefulWidget {
  final int amId;
  final int accId;
  final String amName;
  const NewCollectionScreen({
    super.key,
    required this.amId,
    required this.accId,
    required this.amName,
  });

  @override
  State<NewCollectionScreen> createState() => _NewCollectionScreenState();
}

class _NewCollectionScreenState extends State<NewCollectionScreen> {
  final _amountCtl = TextEditingController();
  final _notesCtl = TextEditingController();
  DateTime _date = DateTime.now();
  bool _busy = false;
  String? _error;
  // Effective balance = server.balance + Σ pending deltas on this acc.
  // Loaded eagerly in initState so the user sees what the customer
  // owes BEFORE typing an amount. Refreshed by _amountCtl listener so
  // the "بعد القبض" preview tracks live as the user types.
  double _balance = 0;
  bool _balanceLoading = true;

  @override
  void initState() {
    super.initState();
    _loadBalance();
    _amountCtl.addListener(() => setState(() {}));
  }

  Future<void> _loadBalance() async {
    final c = await LocalDb.instance.customerByAccId(widget.accId);
    final deltas = await LocalDb.instance.pendingDeltas();
    if (!mounted) return;
    final serverBal = (c?['balance'] as num?)?.toDouble() ?? 0;
    setState(() {
      _balance = serverBal + (deltas[widget.accId] ?? 0);
      _balanceLoading = false;
    });
  }

  @override
  void dispose() {
    _amountCtl.dispose();
    _notesCtl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 1)),
      locale: const Locale('ar'),
    );
    if (picked != null) setState(() => _date = picked);
  }

  int _intDate(DateTime d) => d.year * 10000 + d.month * 100 + d.day;

  Future<void> _save() async {
    final amount = double.tryParse(_amountCtl.text.replaceAll(',', '.')) ?? 0;
    if (amount <= 0) {
      setState(() => _error = 'أدخل قيمة صحيحة');
      return;
    }
    setState(() { _busy = true; _error = null; });
    final user = await AuthService.instance.currentUser();
    if (user == null) {
      setState(() { _busy = false; _error = 'لا يوجد مستخدم نشط'; });
      return;
    }
    final notes = _notesCtl.text.trim();
    final body = <String, dynamic>{
      'basic_acc_id': widget.accId,
      'amount': amount,
      'int_oper_date': _intDate(_date),
      if (notes.isNotEmpty) 'notes': notes,
      'am_name': widget.amName,
    };
    final opSeq = await LocalDb.instance.nextOpSeq();
    // Collection credits the customer → balance falls (delta negative).
    await LocalDb.instance.insertPendingOp(
      opSeq: opSeq,
      opType: 'collection',
      userId: user['user_id'] as int,
      body: body,
      affectedAccId: widget.accId,
      delta: -amount,
    );
    // Kick a push attempt — best-effort, non-blocking. The home screen
    // periodic push will retry if this one fails.
    SyncService.instance.pushPending().then((_) {}, onError: (_) {});
    if (!mounted) return;
    setState(() => _busy = false);
    // intDate captured before opening the success dialog so the print
    // path uses the same date the user selected (not "today" if the
    // dialog stays open across midnight). The op_seq ↔ server_oper_id
    // mapping isn't visible until the push lands, so we print with
    // serverOperId=null — Kotlin renders "— محلّيّة —" then.
    final intDateForPrint = _intDate(_date);
    final result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14)),
        title: Row(children: [
          Icon(Icons.check_circle, color: Colors.green.shade700),
          const SizedBox(width: 8),
          const Expanded(child: Text('تمّ حفظ سند القبض')),
        ]),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('العميل: ${widget.amName}'),
            const SizedBox(height: 4),
            Text('القيمة: ${amount.toStringAsFixed(2)} جنيه',
                style: const TextStyle(
                    fontWeight: FontWeight.bold, fontSize: 16)),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(
                  horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.amber.shade50,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(children: [
                Icon(Icons.cloud_upload_outlined,
                    size: 14, color: Colors.amber.shade800),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    'سيُرفع تلقائياً عند توفّر الشبكة',
                    style: TextStyle(
                        fontSize: 12, color: Colors.black87),
                  ),
                ),
              ]),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('print'),
            child: const Text('طباعة'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('done'),
            child: const Text('حسناً'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (result == 'print') {
      // Render + open the preview before popping back to the customer
      // detail screen, so the print path keeps the same Navigator.
      // Balance facts: _balance is the customer's effective balance AS
      // OF the moment the screen opened (server + earlier pending deltas
      // not including this sanad). After the collection it's reduced
      // by the amount paid.
      try {
        await PrintService.instance.printSanad(
          context: context,
          amount: amount,
          customerName: widget.amName,
          customerAccId: widget.accId,
          intDate: intDateForPrint,
          notes: notes.isEmpty ? null : notes,
          balanceBefore: _balance,
          balanceAfter: _balance - amount,
        );
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('تعذّرت الطباعة: $e')),
          );
        }
      }
    }
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final d = _date;
    final dateStr =
        '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('سند قبض جديد')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _customerBalanceCard(),
              const SizedBox(height: 16),
              TextField(
                controller: _amountCtl,
                decoration: const InputDecoration(
                  labelText: 'قيمة التحصيل',
                  prefixIcon: Icon(Icons.attach_money),
                  border: OutlineInputBorder(),
                ),
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                ],
                style: const TextStyle(
                    fontSize: 22, fontWeight: FontWeight.bold),
                enabled: !_busy,
              ),
              const SizedBox(height: 12),
              InkWell(
                onTap: _busy ? null : _pickDate,
                child: InputDecorator(
                  decoration: const InputDecoration(
                    labelText: 'التاريخ',
                    prefixIcon: Icon(Icons.calendar_today),
                    border: OutlineInputBorder(),
                  ),
                  child: Text(dateStr),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _notesCtl,
                decoration: const InputDecoration(
                  labelText: 'ملاحظات (اختياري)',
                  prefixIcon: Icon(Icons.note_outlined),
                  border: OutlineInputBorder(),
                ),
                maxLength: 250,
                enabled: !_busy,
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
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

  // ── Customer + balance card — replaces the older "العميل" tile.
  // Shows the effective balance prominently so the operator knows
  // exactly what the customer owes, plus a live "بعد القبض" preview
  // that updates as they type the amount.
  Widget _customerBalanceCard() {
    final amountTyped =
        double.tryParse(_amountCtl.text.replaceAll(',', '.')) ?? 0;
    final after = _balance - amountTyped;

    Color colorFor(double v) => v > 0
        ? Colors.red.shade700
        : (v < 0 ? Colors.green.shade700 : Colors.grey.shade600);
    String labelFor(double v) =>
        v > 0 ? 'عليه' : (v < 0 ? 'له' : 'مسدد');

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Colors.blue.shade50, Colors.blue.shade100],
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.blue.shade200),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(Icons.person, color: Colors.blue.shade700, size: 18),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                widget.amName,
                style: const TextStyle(
                    fontSize: 16, fontWeight: FontWeight.bold),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ]),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // BEFORE (current)
              Expanded(
                child: _balanceColumn(
                  label: 'الرصيد الحالي',
                  value: _balance,
                  color: colorFor(_balance),
                  trailing: labelFor(_balance),
                  loading: _balanceLoading,
                ),
              ),
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 8),
                child: Icon(Icons.arrow_forward,
                    color: Colors.grey.shade500, size: 18),
              ),
              // AFTER (live preview)
              Expanded(
                child: _balanceColumn(
                  label: 'بعد القبض',
                  value: after,
                  color: colorFor(after),
                  trailing: labelFor(after),
                  loading: false,
                  highlight: amountTyped > 0,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _balanceColumn({
    required String label,
    required double value,
    required Color color,
    required String trailing,
    required bool loading,
    bool highlight = false,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: highlight
            ? Colors.white.withOpacity(0.85)
            : Colors.white.withOpacity(0.5),
        borderRadius: BorderRadius.circular(8),
        border: highlight
            ? Border.all(color: color.withOpacity(0.4), width: 1.2)
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: TextStyle(
                  fontSize: 10.5, color: Colors.grey.shade700)),
          const SizedBox(height: 2),
          if (loading)
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  value == 0 ? '0' : value.abs().toStringAsFixed(2),
                  style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: color),
                ),
                const SizedBox(width: 4),
                Padding(
                  padding: const EdgeInsets.only(bottom: 1),
                  child: Text(
                    trailing,
                    style: TextStyle(
                        fontSize: 10,
                        color: color.withOpacity(0.85),
                        fontWeight: FontWeight.w500),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}
