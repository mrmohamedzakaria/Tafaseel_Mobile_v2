import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../db/local.dart';
import 'customer_edit_screen.dart';
import 'new_collection_screen.dart';
import 'new_invoice_screen.dart';
import 'statement_screen.dart';

/// Per-customer screen reached by tapping a row in home. Shows the
/// effective balance (server.balance + Σ pending deltas), basic info,
/// and the entry points to create offline operations for this
/// customer (collection/invoice/return/etc.). Phase 3 ships only
/// "new collection" — invoice/return follow in Phase 3g.
class CustomerDetailScreen extends StatefulWidget {
  final int amId;
  final int accId;
  const CustomerDetailScreen({
    super.key,
    required this.amId,
    required this.accId,
  });

  @override
  State<CustomerDetailScreen> createState() => _CustomerDetailScreenState();
}

class _CustomerDetailScreenState extends State<CustomerDetailScreen> {
  Map<String, Object?>? _customer;
  double _pendingDelta = 0;
  int _pendingForThis = 0;
  // Loaded once on entry — discount rate + mode for the info card.
  // Null when no customer_defaults row exists yet.
  ({double rate, String mode})? _discount;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final c = await LocalDb.instance.customerByAccId(widget.accId);
    final deltas = await LocalDb.instance.pendingDeltas();
    final allPending = await LocalDb.instance.listAllPending();
    final mine = allPending.where(
        (p) => p['affected_acc_id'] == widget.accId).length;
    final disc = await LocalDb.instance.getCustomerDiscount(widget.amId);
    if (!mounted) return;
    setState(() {
      _customer = c;
      _pendingDelta = deltas[widget.accId] ?? 0;
      _pendingForThis = mine;
      _discount = disc;
    });
  }

  Future<void> _newCollection() async {
    final c = _customer;
    if (c == null) return;
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => NewCollectionScreen(
        amId: widget.amId, accId: widget.accId,
        amName: c['am_name'] as String,
      )),
    );
    if (saved == true) await _load();
  }

  Future<void> _newInvoice({required bool isReturn}) async {
    final c = _customer;
    if (c == null) return;
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => NewInvoiceScreen(
        amId: widget.amId, accId: widget.accId,
        amName: c['am_name'] as String,
        isReturn: isReturn,
      )),
    );
    if (saved == true) await _load();
  }

  String _fmtBalance(double v) {
    final s = v.abs().toStringAsFixed(2);
    if (v > 0) return 'عليه $s';
    if (v < 0) return 'له $s';
    return '0';
  }

  Future<void> _editCustomer() async {
    final c = _customer;
    if (c == null) return;
    // Pre-fill with current values so the edit screen opens on a
    // populated form rather than blank fields.
    final disc = await LocalDb.instance.getCustomerDiscount(widget.amId);
    if (!mounted) return;
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => CustomerEditScreen(
        amId: widget.amId,
        accId: widget.accId,
        currentName: c['am_name'] as String,
        currentTel: c['tel'] as String?,
        currentDiscount: disc?.rate ?? 0,
        currentDiscountMode: disc?.mode ?? 'immediate',
      )),
    );
    if (saved == true) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final c = _customer;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: Text(c == null ? '...' : c['am_name'] as String),
          actions: [
            if (c != null)
              IconButton(
                icon: const Icon(Icons.edit_outlined),
                tooltip: 'تعديل بيانات العميل',
                onPressed: _editCustomer,
              ),
          ],
        ),
        body: c == null
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    _balanceCard(c),
                    const SizedBox(height: 16),
                    _infoCard(c),
                    const SizedBox(height: 24),
                    _actionGroup(),
                    if (_pendingForThis > 0) ...[
                      const SizedBox(height: 16),
                      _pendingNotice(),
                    ],
                  ],
                ),
              ),
      ),
    );
  }

  // ── Balance card — full-width gradient based on debit/credit/zero.
  // The colored band on the right echoes the red/green semantics from
  // the home list, but at much larger scale so it reads instantly when
  // the customer card opens.
  Widget _balanceCard(Map<String, Object?> c) {
    final serverBal = (c['balance'] as num?)?.toDouble() ?? 0;
    final effective = serverBal + _pendingDelta;
    final isOwed = effective > 0;
    final isCredit = effective < 0;
    final colors = isOwed
        ? [Colors.red.shade400, Colors.red.shade700]
        : (isCredit
            ? [Colors.green.shade400, Colors.green.shade700]
            : [Colors.grey.shade500, Colors.grey.shade700]);
    final label = isOwed ? 'عليه' : (isCredit ? 'له' : 'مسدد');
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: colors,
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
        ),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: colors[1].withOpacity(0.3),
            blurRadius: 8,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          Text('الرصيد الحالي',
              style: TextStyle(
                  fontSize: 12,
                  color: Colors.white.withOpacity(0.85),
                  letterSpacing: 1)),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                effective == 0 ? '0' : effective.abs().toStringAsFixed(2),
                style: const TextStyle(
                    fontSize: 36,
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.5),
              ),
              const SizedBox(width: 8),
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  label,
                  style: TextStyle(
                      fontSize: 14,
                      color: Colors.white.withOpacity(0.9),
                      fontWeight: FontWeight.w500),
                ),
              ),
            ],
          ),
          if (_pendingDelta != 0) ...[
            const SizedBox(height: 12),
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.18),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.schedule,
                      size: 13, color: Colors.white),
                  const SizedBox(width: 5),
                  Text(
                    'يشمل ${_fmtBalance(_pendingDelta)} قيد الرفع',
                    style: const TextStyle(
                        fontSize: 11, color: Colors.white),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _infoCard(Map<String, Object?> c) {
    final tel  = (c['tel'] as String?) ?? '';
    final code = (c['am_code'] as int?) ?? 0;
    // Discount facts come from the customer_defaults table (loaded
    // alongside the customer in _load). When no row exists, the
    // customer is treated as 'immediate' with rate 0.
    final discRate = _discount?.rate ?? 0;
    final discMode = _discount?.mode ?? 'immediate';

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.grey.shade200),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _row(Icons.tag, 'كود العميل', '$code'),
            Divider(height: 1, color: Colors.grey.shade100),
            _row(Icons.phone_outlined, 'هاتف',
                tel.isEmpty ? '—' : tel,
                copyable: tel.isNotEmpty),
            Divider(height: 1, color: Colors.grey.shade100),
            _row(
              Icons.percent_outlined,
              'الخصم الافتراضي',
              discRate > 0
                  ? '${discRate.toStringAsFixed(2)} ج / قطعة'
                  : '—',
              valueColor: discRate > 0 ? Colors.green.shade700 : null,
            ),
            Divider(height: 1, color: Colors.grey.shade100),
            _row(
              discMode == 'periodic' ? Icons.schedule : Icons.flash_on,
              'نمط الخصم',
              discMode == 'periodic' ? 'دوري' : 'أوّل بأوّل',
              valueColor: discMode == 'periodic'
                  ? Colors.amber.shade800
                  : Colors.blue.shade700,
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(IconData icon, String label, String value,
      {Color? valueColor, bool copyable = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Icon(icon, size: 17, color: Colors.grey.shade500),
          const SizedBox(width: 12),
          Expanded(child: Text(label,
              style: TextStyle(
                  color: Colors.grey.shade600, fontSize: 13))),
          Text(value,
              style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13.5,
                  color: valueColor)),
          if (copyable) ...[
            const SizedBox(width: 6),
            InkWell(
              onTap: () {
                Clipboard.setData(ClipboardData(text: value));
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                  content: Text('تمّ نسخ: $value'),
                  duration: const Duration(seconds: 1),
                ));
              },
              borderRadius: BorderRadius.circular(20),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(Icons.copy_outlined,
                    size: 14, color: Colors.grey.shade500),
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ── Action grid: 2×2 layout for the four primary operations.
  // Visual emphasis tracks frequency: invoice + collection are large
  // filled buttons, return + statement are smaller outlined ones.
  Widget _actionGroup() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Text(
            'إجراءات',
            style: TextStyle(
                fontSize: 12,
                color: Colors.grey.shade600,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _actionTile(
                icon: Icons.receipt_long,
                label: 'فاتورة',
                color: Colors.blue.shade700,
                bg: Colors.blue.shade50,
                onTap: () => _newInvoice(isReturn: false),
                primary: true,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _actionTile(
                icon: Icons.payments,
                label: 'سند قبض',
                color: Colors.green.shade700,
                bg: Colors.green.shade50,
                onTap: _newCollection,
                primary: true,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _actionTile(
                icon: Icons.assignment_return_outlined,
                label: 'مرتجع',
                color: Colors.orange.shade800,
                bg: Colors.orange.shade50,
                onTap: () => _newInvoice(isReturn: true),
                primary: false,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _actionTile(
                icon: Icons.account_balance_wallet_outlined,
                label: 'كشف حساب',
                color: Colors.purple.shade700,
                bg: Colors.purple.shade50,
                onTap: () {
                  final c = _customer;
                  if (c == null) return;
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => StatementScreen(
                      accId: widget.accId,
                      amName: c['am_name'] as String,
                    )),
                  );
                },
                primary: false,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _actionTile({
    required IconData icon,
    required String label,
    required Color color,
    required Color bg,
    required VoidCallback onTap,
    required bool primary,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: EdgeInsets.symmetric(vertical: primary ? 18 : 14),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withOpacity(0.3), width: 1),
          ),
          child: Column(
            children: [
              Icon(icon, color: color, size: primary ? 30 : 24),
              SizedBox(height: primary ? 8 : 6),
              Text(
                label,
                style: TextStyle(
                    color: color,
                    fontSize: primary ? 14 : 13,
                    fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pendingNotice() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.amber.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.amber.shade200),
      ),
      child: Row(
        children: [
          Icon(Icons.schedule, color: Colors.amber.shade800),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'يوجد $_pendingForThis سجلّ قيد الرفع لهذا العميل',
              style: TextStyle(color: Colors.amber.shade900),
            ),
          ),
        ],
      ),
    );
  }
}
