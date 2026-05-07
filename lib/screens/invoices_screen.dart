import 'package:flutter/material.dart';

import '../db/local.dart';
import '../services/auth.dart';
import '../services/print_service.dart';

/// Cross-customer invoice browser. Reads from the local `invoices`
/// mirror table populated by `/sync/snapshot`. Lets the user filter
/// by:
///   • date range (today / this week / this month / all)
///   • origin (server-created / this device / other devices)
///   • type (sale / return)
///   • free-text search on customer name + oper_code
///
/// Each row carries an origin badge so a user juggling multiple
/// devices can immediately tell who created what.
class InvoicesScreen extends StatefulWidget {
  const InvoicesScreen({super.key});

  @override
  State<InvoicesScreen> createState() => _InvoicesScreenState();
}

enum _OriginFilter { all, server, mine, others }
enum _DateFilter { all, today, week, month }

class _InvoicesScreenState extends State<InvoicesScreen> {
  List<Map<String, Object?>> _rows = const [];
  String? _myDeviceUuid;
  _OriginFilter _origin = _OriginFilter.all;
  _DateFilter _date = _DateFilter.month;
  int? _section; // null = both, 1 = sale, 2 = return
  final _searchCtl = TextEditingController();
  bool _loading = true;
  int _printingFor = 0;

  @override
  void initState() {
    super.initState();
    _searchCtl.addListener(_load);
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    _myDeviceUuid = await AuthService.instance.deviceUuid();
    await _load();
  }

  @override
  void dispose() {
    _searchCtl.removeListener(_load);
    _searchCtl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    int dateFrom = 0;
    if (_date != _DateFilter.all) {
      final now = DateTime.now();
      DateTime cutoff;
      switch (_date) {
        case _DateFilter.today: cutoff = DateTime(now.year, now.month, now.day);
        case _DateFilter.week:  cutoff = now.subtract(const Duration(days: 7));
        case _DateFilter.month: cutoff = now.subtract(const Duration(days: 30));
        case _DateFilter.all:   cutoff = now;
      }
      dateFrom = cutoff.year * 10000 + cutoff.month * 100 + cutoff.day;
    }

    final rows = await LocalDb.instance.listInvoices(
      originDeviceUuid: switch (_origin) {
        _OriginFilter.server => '',
        _OriginFilter.mine   => _myDeviceUuid,
        _ => null,
      },
      notOriginDeviceUuid: _origin == _OriginFilter.others ? _myDeviceUuid : null,
      dateFrom: dateFrom,
      sectionTypeNo: _section,
      searchQuery: _searchCtl.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _loading = false;
    });
  }

  Future<void> _print(Map<String, Object?> r) async {
    final operId = r['oper_id'] as int?;
    if (operId == null) return;
    setState(() => _printingFor = operId);
    try {
      // Synthesize the body shape PrintService expects. The mirror tables
      // already contain everything; PrintService._resolveInvoiceBody will
      // detect the `item_id == 0` placeholder line and pull the real
      // lines from the mirror.
      final amName = r['am_name'] as String? ?? '';
      final isReturn = r['section_type_no'] == 2;
      await PrintService.instance.printInvoice(
        context: context,
        type: isReturn ? 'return' : 'invoice',
        body: {
          'header': {
            'basic_acc_id':       r['basic_acc_id'],
            'int_oper_date':      r['int_oper_date'],
            'int_oper_due_date':  r['int_oper_due_date'],
            'oper_disc_value':    r['oper_disc_value'],
            'notes':              r['notes'],
            'am_name':            amName,
          },
          // PrintService._resolveInvoiceBody triggers on item_id == 0
          // and merges the real mirror lines into the body.
          'lines': [
            {
              'item_id': 0,
              'qty': 1.0,
              'price': (r['oper_net_value'] as num?)?.toDouble() ?? 0,
              'item_name': '',
              'item_code': '',
            }
          ],
        },
        serverOperId: operId,
        customerName: amName,
      );
    } finally {
      if (mounted) setState(() => _printingFor = 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('الفواتير'),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(112),
            child: _buildFilters(),
          ),
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _rows.isEmpty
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

  Widget _buildFilters() {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Column(
        children: [
          TextField(
            controller: _searchCtl,
            decoration: InputDecoration(
              isDense: true,
              hintText: 'بحث: اسم العميل أو رقم الفاتورة',
              prefixIcon: const Icon(Icons.search, size: 20),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12, vertical: 8),
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _chip('الكلّ', _date == _DateFilter.all,
                    () => setState(() { _date = _DateFilter.all; _load(); })),
                _chip('اليوم', _date == _DateFilter.today,
                    () => setState(() { _date = _DateFilter.today; _load(); })),
                _chip('أسبوع', _date == _DateFilter.week,
                    () => setState(() { _date = _DateFilter.week; _load(); })),
                _chip('شهر', _date == _DateFilter.month,
                    () => setState(() { _date = _DateFilter.month; _load(); })),
                const SizedBox(width: 12),
                _chip('🟢 سيرفر', _origin == _OriginFilter.server,
                    () => setState(() {
                      _origin = _origin == _OriginFilter.server
                          ? _OriginFilter.all : _OriginFilter.server;
                      _load();
                    })),
                _chip('📱 جهازي', _origin == _OriginFilter.mine,
                    () => setState(() {
                      _origin = _origin == _OriginFilter.mine
                          ? _OriginFilter.all : _OriginFilter.mine;
                      _load();
                    })),
                _chip('🔵 أجهزة أخرى', _origin == _OriginFilter.others,
                    () => setState(() {
                      _origin = _origin == _OriginFilter.others
                          ? _OriginFilter.all : _OriginFilter.others;
                      _load();
                    })),
                const SizedBox(width: 12),
                _chip('بيع', _section == 1, () => setState(() {
                  _section = _section == 1 ? null : 1; _load();
                })),
                _chip('مرتجع', _section == 2, () => setState(() {
                  _section = _section == 2 ? null : 2; _load();
                })),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(String label, bool selected, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: ChoiceChip(
        label: Text(label, style: const TextStyle(fontSize: 12)),
        selected: selected,
        onSelected: (_) => onTap(),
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
            Icon(Icons.receipt_long_outlined, size: 64,
                color: Colors.grey.shade400),
            const SizedBox(height: 16),
            const Text('لا توجد فواتير ضمن الفلاتر',
                style: TextStyle(fontSize: 16)),
          ],
        ),
      ),
    );
  }

  Widget _row(Map<String, Object?> r) {
    final operId = r['oper_id'] as int? ?? 0;
    final operCode = r['oper_code'];
    final amName = r['am_name'] as String? ?? '';
    final dateInt = r['int_oper_date'] as int? ?? 0;
    final net = (r['oper_net_value'] as num?)?.toDouble() ?? 0;
    final isReturn = r['section_type_no'] == 2;
    final origin = r['origin_device_uuid'] as String?;

    final originBadge = _originBadge(origin);
    final dateStr = _fmtDate(dateInt);

    return ListTile(
      leading: Container(
        width: 40, height: 40,
        decoration: BoxDecoration(
          color: isReturn ? Colors.orange.shade50 : Colors.blue.shade50,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Icon(
          isReturn ? Icons.assignment_return_outlined
                   : Icons.receipt_long_outlined,
          color: isReturn ? Colors.orange.shade700 : Colors.blue.shade700,
          size: 22,
        ),
      ),
      title: Row(children: [
        Text('#${operCode ?? operId}',
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(width: 8),
        originBadge,
      ]),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(amName, maxLines: 1, overflow: TextOverflow.ellipsis),
          Text('$dateStr  ·  ${net.toStringAsFixed(2)}',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade700)),
        ],
      ),
      trailing: _printingFor == operId
          ? const SizedBox(
              width: 24, height: 24,
              child: CircularProgressIndicator(strokeWidth: 2))
          : IconButton(
              icon: const Icon(Icons.print_outlined),
              tooltip: 'طباعة',
              onPressed: () => _print(r),
            ),
      onTap: _printingFor == operId ? null : () => _print(r),
    );
  }

  Widget _originBadge(String? originDeviceUuid) {
    final (label, color) = _originLabel(originDeviceUuid);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(label, style: TextStyle(
          fontSize: 10, color: color, fontWeight: FontWeight.w600)),
    );
  }

  (String, Color) _originLabel(String? originDeviceUuid) {
    if (originDeviceUuid == null) return ('🟢 سيرفر', Colors.green.shade700);
    if (_myDeviceUuid != null && originDeviceUuid == _myDeviceUuid) {
      return ('📱 جهازي', Colors.blue.shade700);
    }
    return ('🔵 جهاز آخر', Colors.purple.shade700);
  }

  String _fmtDate(int yyyymmdd) {
    if (yyyymmdd <= 0) return '-';
    final y = yyyymmdd ~/ 10000;
    final m = (yyyymmdd ~/ 100) % 100;
    final d = yyyymmdd % 100;
    return '${d.toString().padLeft(2, '0')}/'
           '${m.toString().padLeft(2, '0')}/$y';
  }
}
