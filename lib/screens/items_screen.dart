import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../db/local.dart';

/// Items browser — read-only catalogue view of the local `items`
/// mirror. Layout mirrors the home_screen treatment (stats strip,
/// search, filter chips, list) so navigation feels coherent across
/// the app.
class ItemsScreen extends StatefulWidget {
  const ItemsScreen({super.key});

  @override
  State<ItemsScreen> createState() => _ItemsScreenState();
}

class _ItemsScreenState extends State<ItemsScreen> {
  final _searchCtl = TextEditingController();
  final _scrollCtl = ScrollController();
  List<Map<String, Object?>> _items = const [];
  bool _loading = true;
  Timer? _debounce;

  // Stats over the full items table — independent of filter/search.
  int _total = 0, _priced = 0, _unpriced = 0;
  double _avgPrice = 0, _maxPrice = 0, _minPrice = 0;

  // UI state.
  String _filter = 'all';     // all | priced | unpriced
  String _sort = 'name_asc';  // name_asc | name_desc | price_asc | price_desc | code_asc

  @override
  void initState() {
    super.initState();
    _searchCtl.addListener(_onSearchChange);
    _load();
  }

  @override
  void dispose() {
    _searchCtl.removeListener(_onSearchChange);
    _searchCtl.dispose();
    _scrollCtl.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final rows = await LocalDb.instance.searchItems(
        _searchCtl.text.trim(), filter: _filter, sort: _sort);
    final stats = await LocalDb.instance.itemStats();
    if (!mounted) return;
    setState(() {
      _items = rows;
      _total    = stats.total;
      _priced   = stats.priced;
      _unpriced = stats.unpriced;
      _avgPrice = stats.avgPrice;
      _maxPrice = stats.maxPrice;
      _minPrice = stats.minPrice;
      _loading = false;
    });
  }

  void _onSearchChange() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 200), _load);
  }

  void _setFilter(String f) {
    if (_filter == f) return;
    setState(() => _filter = f);
    _load();
  }

  void _setSort(String s) {
    if (_sort == s) return;
    setState(() => _sort = s);
    _load();
  }

  String _fmtPrice(num v, {bool dash = true}) {
    if (v == 0) return dash ? '—' : '0';
    return v.toStringAsFixed(2);
  }

  String _fmtCompactMoney(double v) {
    if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(1)} م';
    if (v >= 1000)    return '${(v / 1000).toStringAsFixed(1)} ك';
    return v.toStringAsFixed(0);
  }

  String get _sortLabel {
    return switch (_sort) {
      'name_asc'   => 'الاسم ↑',
      'name_desc'  => 'الاسم ↓',
      'price_asc'  => 'السعر ↑',
      'price_desc' => 'السعر ↓',
      'code_asc'   => 'الكود',
      _            => 'الاسم ↑',
    };
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('الأصناف'),
          actions: [
            PopupMenuButton<String>(
              tooltip: 'الترتيب',
              icon: const Icon(Icons.sort),
              onSelected: _setSort,
              itemBuilder: (_) => [
                _sortMenu('name_asc',   'الاسم — أبجدي'),
                _sortMenu('name_desc',  'الاسم — عكسي'),
                _sortMenu('price_asc',  'السعر — تصاعدي'),
                _sortMenu('price_desc', 'السعر — تنازلي'),
                _sortMenu('code_asc',   'الكود'),
              ],
            ),
          ],
        ),
        body: Column(
          children: [
            _statsStrip(),
            _searchBar(),
            _filterChips(),
            _resultMetaRow(),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _items.isEmpty
                      ? _emptyState()
                      : Scrollbar(
                          controller: _scrollCtl,
                          thumbVisibility: false,
                          child: ListView.builder(
                            controller: _scrollCtl,
                            padding: const EdgeInsets.fromLTRB(8, 4, 8, 16),
                            itemCount: _items.length,
                            itemBuilder: (_, i) => _itemCard(_items[i]),
                          ),
                        ),
            ),
          ],
        ),
      ),
    );
  }

  PopupMenuItem<String> _sortMenu(String value, String label) {
    final selected = _sort == value;
    return PopupMenuItem<String>(
      value: value,
      child: Row(children: [
        Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          size: 16,
          color: selected ? Colors.amber.shade700 : Colors.grey.shade500,
        ),
        const SizedBox(width: 10),
        Text(label,
            style: TextStyle(
                fontSize: 13,
                fontWeight:
                    selected ? FontWeight.w600 : FontWeight.normal)),
      ]),
    );
  }

  // ── Stats strip — total / avg price / max-min range ────────────
  Widget _statsStrip() {
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.grey.shade200),
      ),
      child: Row(
        children: [
          Expanded(
            child: _statsCell(
              icon: Icons.inventory_2_outlined,
              label: 'إجمالي',
              value: '$_total',
              sub: 'صنف',
              color: Colors.amber.shade800,
              bg: Colors.amber.shade50,
            ),
          ),
          _statsDivider(),
          Expanded(
            child: _statsCell(
              icon: Icons.attach_money,
              label: 'متوسّط السعر',
              value: _fmtCompactMoney(_avgPrice),
              sub: '$_priced مسعّر',
              color: Colors.green.shade700,
              bg: Colors.green.shade50,
            ),
          ),
          _statsDivider(),
          Expanded(
            child: _statsCell(
              icon: Icons.trending_up,
              label: 'أعلى',
              value: _fmtCompactMoney(_maxPrice),
              sub: _minPrice > 0
                  ? 'أدنى ${_fmtCompactMoney(_minPrice)}'
                  : '—',
              color: Colors.blue.shade700,
              bg: Colors.blue.shade50,
            ),
          ),
        ],
      ),
    );
  }

  Widget _statsDivider() => Container(
        width: 1, height: 38,
        color: Colors.grey.shade200,
        margin: const EdgeInsets.symmetric(horizontal: 4),
      );

  Widget _statsCell({
    required IconData icon, required String label, required String value,
    required String sub, required Color color, required Color bg,
  }) {
    return Column(
      children: [
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
                color: bg, borderRadius: BorderRadius.circular(6)),
            child: Icon(icon, size: 14, color: color),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(label,
                style: TextStyle(
                    fontSize: 11.5,
                    color: Colors.grey.shade600,
                    fontWeight: FontWeight.w500),
                overflow: TextOverflow.ellipsis),
          ),
        ]),
        const SizedBox(height: 4),
        Text(value,
            style: TextStyle(
                fontSize: 15, fontWeight: FontWeight.bold, color: color)),
        const SizedBox(height: 1),
        Text(sub,
            style: TextStyle(fontSize: 9.5, color: Colors.grey.shade500),
            overflow: TextOverflow.ellipsis),
      ],
    );
  }

  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      child: TextField(
        controller: _searchCtl,
        textDirection: TextDirection.rtl,
        decoration: InputDecoration(
          hintText: 'بحث: اسم الصنف أو الكود',
          prefixIcon: const Icon(Icons.search, size: 20),
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          filled: true,
          fillColor: Colors.grey.shade50,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(24),
            borderSide: BorderSide(color: Colors.grey.shade200),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(24),
            borderSide: BorderSide(color: Colors.grey.shade200),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(24),
            borderSide: BorderSide(color: Colors.amber.shade600, width: 1.5),
          ),
          suffixIcon: _searchCtl.text.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.clear, size: 18),
                  onPressed: () => _searchCtl.clear(),
                ),
        ),
      ),
    );
  }

  Widget _filterChips() {
    Widget chip(String value, String label, IconData? icon, Color color) {
      final selected = _filter == value;
      return Padding(
        padding: const EdgeInsets.only(left: 6),
        child: ChoiceChip(
          label: Row(mainAxisSize: MainAxisSize.min, children: [
            if (icon != null) ...[
              Icon(icon,
                  size: 13, color: selected ? Colors.white : color),
              const SizedBox(width: 4),
            ],
            Text(label,
                style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: selected ? Colors.white : color)),
          ]),
          selected: selected,
          onSelected: (_) => _setFilter(value),
          backgroundColor: color.withOpacity(0.08),
          selectedColor: color,
          showCheckmark: false,
          side: BorderSide(
              color: selected ? color : color.withOpacity(0.25)),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
        ),
      );
    }

    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        children: [
          chip('all', 'الكلّ', Icons.inventory_2_outlined,
              Colors.amber.shade700),
          chip('priced', 'مسعّر', Icons.attach_money,
              Colors.green.shade700),
          chip('unpriced', 'بدون سعر', Icons.help_outline,
              Colors.grey.shade700),
        ],
      ),
    );
  }

  Widget _resultMetaRow() {
    final shown = _items.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            shown == _total
                ? '$_total صنف'
                : '$shown من $_total صنف',
            style: TextStyle(color: Colors.grey.shade700, fontSize: 11.5),
          ),
          Row(children: [
            Icon(Icons.swap_vert,
                size: 13, color: Colors.grey.shade500),
            const SizedBox(width: 3),
            Text(_sortLabel,
                style: TextStyle(
                    color: Colors.grey.shade600,
                    fontSize: 11,
                    fontWeight: FontWeight.w500)),
          ]),
        ],
      ),
    );
  }

  Widget _emptyState() {
    final searching = _searchCtl.text.isNotEmpty || _filter != 'all';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              searching ? Icons.search_off : Icons.inventory_2_outlined,
              size: 64,
              color: Colors.grey.shade400,
            ),
            const SizedBox(height: 16),
            Text(
              searching
                  ? 'لا يوجد صنف يطابق'
                  : 'لا توجد أصناف على الجهاز بعد',
              style: const TextStyle(fontSize: 15),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              searching
                  ? 'جرّب تعديل البحث أو الفلتر'
                  : 'اعمل مزامنة من القائمة الرئيسيّة لتنزيل الأصناف',
              style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  // Per-row card. Visual contract:
  //   • Right: code chip on amber-50 background
  //   • Middle: name (1-2 lines) + unit row + first letter dot
  //   • Left: price chip — green when priced, grey when zero
  //   • Top-right: thin colored stripe based on price tier
  //                (encourages instant visual scanning)
  Widget _itemCard(Map<String, Object?> r) {
    final price = (r['price'] as num?)?.toDouble() ?? 0;
    final unit  = (r['unit_name'] as String?) ?? '';
    final code  = (r['item_code'] as String?) ?? '';
    final name  = (r['item_name'] as String?) ?? '';
    final hasPrice = price > 0;
    // Tier colour — top-right stripe + price-chip background.
    final tier = _priceTier(price);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.grey.shade200, width: 1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _showDetails(r),
        child: Stack(
          children: [
            // Tier stripe — left edge, full height (RTL = right side
            // of the visible card from the user's perspective).
            Positioned(
              top: 0, bottom: 0, right: 0,
              child: Container(
                width: 4,
                decoration: BoxDecoration(
                  color: tier.color,
                  borderRadius: const BorderRadius.only(
                    topRight: Radius.circular(12),
                    bottomRight: Radius.circular(12),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 16, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  // Code badge
                  Container(
                    width: 52, height: 52,
                    decoration: BoxDecoration(
                      color: Colors.amber.shade50,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Colors.amber.shade100),
                    ),
                    child: Center(
                      child: Text(
                        code,
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                          color: Colors.amber.shade900,
                        ),
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  // Middle: name + unit + tier label
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          style: const TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              height: 1.3),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (unit.isNotEmpty)
                              _miniChip(Icons.straighten, unit,
                                  Colors.grey.shade600,
                                  Colors.grey.shade100),
                            if (hasPrice)
                              _miniChip(Icons.label_outline, tier.label,
                                  tier.color, tier.color.withOpacity(0.08)),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  // Price column
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Text(
                        _fmtPrice(price),
                        style: TextStyle(
                          color: hasPrice
                              ? Colors.green.shade800
                              : Colors.grey.shade500,
                          fontWeight: FontWeight.bold,
                          fontSize: 17,
                          height: 1.0,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        hasPrice ? 'ج.م' : 'بدون سعر',
                        style: TextStyle(
                            color: hasPrice
                                ? Colors.green.shade700
                                : Colors.grey.shade500,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w500),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _miniChip(IconData icon, String text, Color color, Color bg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 10, color: color),
        const SizedBox(width: 3),
        Text(text,
            style: TextStyle(
                fontSize: 10.5,
                color: color,
                fontWeight: FontWeight.w500)),
      ]),
    );
  }

  // Heuristic price-tier — splits items into bands so the user can
  // visually scan "cheap / mid / premium". Thresholds derived from
  // the avg+max stats; null-safe when stats haven't loaded yet.
  ({Color color, String label}) _priceTier(double p) {
    if (p <= 0) {
      return (color: Colors.grey.shade400, label: '—');
    }
    final avg = _avgPrice;
    if (avg <= 0) {
      return (color: Colors.blue.shade600, label: 'مسعّر');
    }
    if (p < avg * 0.5)  return (color: Colors.teal.shade600,    label: 'منخفض');
    if (p < avg * 1.5)  return (color: Colors.blue.shade600,    label: 'متوسّط');
    if (p < avg * 3.0)  return (color: Colors.orange.shade700,  label: 'مرتفع');
    return (color: Colors.deepPurple.shade400, label: 'متميّز');
  }

  // Detail bottom-sheet — read-only.
  void _showDetails(Map<String, Object?> r) {
    final price    = (r['price'] as num?)?.toDouble() ?? 0;
    final unit     = (r['unit_name'] as String?) ?? '';
    final code     = (r['item_code'] as String?) ?? '';
    final name     = (r['item_name'] as String?) ?? '';
    final convert  = (r['unit_convert'] as num?)?.toDouble() ?? 1;
    final tier     = _priceTier(price);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius:
            BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => Directionality(
        textDirection: TextDirection.rtl,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(children: [
                Container(
                  width: 56, height: 56,
                  decoration: BoxDecoration(
                    color: Colors.amber.shade50,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.amber.shade200),
                  ),
                  child: Center(
                    child: Text(code,
                        style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            color: Colors.amber.shade900)),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(name,
                          style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.bold,
                              height: 1.25)),
                      if (price > 0) ...[
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: tier.color.withOpacity(0.1),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(tier.label,
                              style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: tier.color)),
                        ),
                      ],
                    ],
                  ),
                ),
              ]),
              const SizedBox(height: 18),
              _detailRow(Icons.attach_money, 'سعر البيع',
                  price > 0 ? '${price.toStringAsFixed(2)} ج.م' : '—',
                  valueColor: price > 0 ? Colors.green.shade700 : null),
              _divider(),
              _detailRow(Icons.straighten, 'الوحدة',
                  unit.isEmpty ? '—' : unit),
              _divider(),
              _detailRow(Icons.tag, 'الكود', code,
                  copyable: code.isNotEmpty),
              if (convert != 1) ...[
                _divider(),
                _detailRow(Icons.swap_horiz, 'مُعامل التحويل',
                    convert.toString()),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _divider() => Divider(height: 18, color: Colors.grey.shade100);

  Widget _detailRow(IconData icon, String label, String value,
      {Color? valueColor, bool copyable = false}) {
    return Row(
      children: [
        Icon(icon, size: 18, color: Colors.grey.shade500),
        const SizedBox(width: 12),
        Expanded(
          child: Text(label,
              style: TextStyle(
                  fontSize: 13, color: Colors.grey.shade600)),
        ),
        Text(
          value,
          style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: valueColor),
        ),
        if (copyable && value.isNotEmpty) ...[
          const SizedBox(width: 8),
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
    );
  }
}
