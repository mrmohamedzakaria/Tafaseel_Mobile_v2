import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../db/local.dart';
import '../services/auth.dart';
import '../services/print_service.dart';
import '../services/sync.dart';

/// Offline invoice composer — mirrors the web `/invoice/new` form
/// field-for-field. Same form drives **sales** and **return**, with
/// `isReturn` flipping the op_type, delta sign, title, and removing
/// the cash/credit + due-date controls (web's return form lacks them).
///
/// What the web form has (and we replicate):
///   - Customer header (passed in from caller)
///   - Date picker
///   - Payment type toggle (نقدي/آجل) — sales only; sets due_date
///   - Due-date picker (visible only when آجل)
///   - Lines: item + qty + price (no per-line discount in web)
///   - Invoice-level discount
///   - Invoice notes
class NewInvoiceScreen extends StatefulWidget {
  final int amId;
  final int accId;
  final String amName;
  final bool isReturn;
  const NewInvoiceScreen({
    super.key,
    required this.amId,
    required this.accId,
    required this.amName,
    this.isReturn = false,
  });

  @override
  State<NewInvoiceScreen> createState() => _NewInvoiceScreenState();
}

class _Line {
  final int itemId;
  final int typeId;
  final int unitId;
  final int unitDataId;
  final String unitName;
  final double unitConvert;
  final String itemCode;
  final String itemName;
  double qty;
  double price;
  _Line({
    required this.itemId,
    required this.typeId,
    required this.unitId,
    required this.unitDataId,
    required this.unitName,
    required this.unitConvert,
    required this.itemCode,
    required this.itemName,
    required this.qty,
    required this.price,
  });

  double get gross => qty * price;
}

class _NewInvoiceScreenState extends State<NewInvoiceScreen> {
  final List<_Line> _lines = [];
  final _invoiceDiscCtl = TextEditingController();
  final _notesCtl = TextEditingController();
  DateTime _date = DateTime.now();
  DateTime? _dueDate;
  // 'cash' | 'credit' — mirrors web's oper_type form value. Sales only;
  // returns ignore this and never carry a due date. Default credit:
  // matches the typical sales motion (most field invoices are credit
  // sold to customers with running balances; cash is the exception).
  String _operType = 'credit';
  bool _busy = false;
  String? _error;
  // Per-customer discount profile, loaded once on open. The mode
  // ('immediate' | 'periodic') decides whether the auto-discount fills
  // the invoice's discount field; the rate is the per-piece amount.
  // Both null until the customer's defaults row finishes loading.
  double? _customerDiscRate;
  String? _customerDiscMode;
  // Tracks whether the user has manually edited the discount field —
  // once they have, we stop auto-recomputing on qty change so we don't
  // clobber their override.
  bool _userEditedDisc = false;

  @override
  void initState() {
    super.initState();
    _loadCustomerDiscount();
    _invoiceDiscCtl.addListener(() {
      // Mark as user-edited once the field's value diverges from what
      // the auto-fill would have written. addListener fires for every
      // change including programmatic ones, so we compare instead of
      // setting unconditionally.
      final typed = double.tryParse(
          _invoiceDiscCtl.text.replaceAll(',', '.')) ?? 0;
      final auto = _autoDiscount;
      if ((typed - auto).abs() > 0.005) _userEditedDisc = true;
    });
  }

  Future<void> _loadCustomerDiscount() async {
    final d = await LocalDb.instance.getCustomerDiscount(widget.amId);
    if (!mounted || d == null) return;
    setState(() {
      _customerDiscRate = d.rate;
      _customerDiscMode = d.mode;
    });
    _refreshAutoDiscount();
  }

  /// What the auto-discount would compute right now, given the lines
  /// + customer rate + mode. Returns 0 in periodic mode (the operator
  /// will issue a sanad later).
  double get _autoDiscount {
    if (widget.isReturn) return 0;  // returns never auto-discount
    if (_customerDiscMode != 'immediate') return 0;
    final rate = _customerDiscRate ?? 0;
    if (rate <= 0) return 0;
    final qty = _lines.fold<double>(0, (s, l) => s + l.qty);
    return qty * rate;
  }

  /// Push the auto-discount into the field unless the user has typed
  /// something else. Called whenever the line list changes.
  void _refreshAutoDiscount() {
    if (_userEditedDisc) return;
    final v = _autoDiscount;
    final text = v <= 0 ? '' : v.toStringAsFixed(2);
    if (_invoiceDiscCtl.text != text) {
      // Replace text without firing a "user edit" classification.
      _invoiceDiscCtl.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    }
  }

  @override
  void dispose() {
    _invoiceDiscCtl.dispose();
    _notesCtl.dispose();
    super.dispose();
  }

  double get _grossTotal => _lines.fold(0, (s, l) => s + l.gross);
  double get _invoiceDisc =>
      double.tryParse(_invoiceDiscCtl.text.replaceAll(',', '.')) ?? 0;
  double get _netTotal {
    final base = _grossTotal - _invoiceDisc;
    return base < 0 ? 0 : base;
  }

  Future<void> _pickDate({bool isDue = false}) async {
    final initial = isDue ? (_dueDate ?? _date) : _date;
    final picked = await showDatePicker(
      context: context, initialDate: initial,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 365)),
      locale: const Locale('ar'),
    );
    if (picked != null) {
      setState(() {
        if (isDue) {
          _dueDate = picked;
        } else {
          _date = picked;
        }
      });
    }
  }

  int _intDate(DateTime d) => d.year * 10000 + d.month * 100 + d.day;

  Future<void> _addLine() async {
    final added = await showDialog<_Line>(
      context: context,
      builder: (_) => _ItemPickerDialog(accId: widget.accId),
    );
    if (added != null) {
      setState(() => _lines.add(added));
      _refreshAutoDiscount();
    }
  }

  Future<void> _editLine(int index) async {
    final ln = _lines[index];
    final edited = await showDialog<_Line>(
      context: context,
      builder: (_) => _ItemPickerDialog(initial: ln, accId: widget.accId),
    );
    if (edited != null) {
      setState(() => _lines[index] = edited);
      _refreshAutoDiscount();
    }
  }

  void _removeLine(int index) {
    setState(() => _lines.removeAt(index));
    _refreshAutoDiscount();
  }

  Future<void> _save() async {
    if (_lines.isEmpty) {
      setState(() => _error = 'أضف بنداً واحداً على الأقل');
      return;
    }
    if (_netTotal <= 0) {
      setState(() => _error = 'الصافي يجب أن يكون أكبر من صفر');
      return;
    }
    // Due date is optional for credit invoices — web's invoice_new
    // accepts an empty due_date and stores 0, so mirror that.
    setState(() { _busy = true; _error = null; });
    final user = await AuthService.instance.currentUser();
    if (user == null) {
      setState(() { _busy = false; _error = 'لا يوجد مستخدم نشط'; });
      return;
    }

    // Build server-shape body — keys match the web's call to
    // db.create_sales_invoice / create_return_invoice exactly. Only
    // sales carry int_oper_due_date; returns omit it (web's invoice_return
    // route doesn't send pay_method_id or due_date either).
    final header = <String, dynamic>{
      'basic_acc_id':    widget.accId,
      'int_oper_date':   _intDate(_date),
      'oper_disc_value': _invoiceDisc,
      'notes':           _notesCtl.text.trim().isEmpty
                          ? null : _notesCtl.text.trim(),
      'am_name':         widget.amName,
    };
    if (!widget.isReturn) {
      header['int_oper_due_date'] =
          _operType == 'credit' && _dueDate != null ? _intDate(_dueDate!) : 0;
    }
    final body = {
      'header': header,
      'lines': _lines.map((l) => {
        'item_id':      l.itemId,
        'type_id':      l.typeId,
        'unit_id':      l.unitId,
        'unit_data_id': l.unitDataId,
        'unit_name':    l.unitName,
        'unit_convert': l.unitConvert,
        'qty':          l.qty,
        'price':        l.price,
        // item_name + item_code aren't consumed by the server
        // (_normalize_lines ignores unknown keys), but we include them
        // so the offline PDF builder can render line text without a
        // round-trip to the items table.
        'item_name':    l.itemName,
        'item_code':    l.itemCode,
      }).toList(),
    };

    final opType = widget.isReturn ? 'return' : 'invoice';
    final delta = widget.isReturn ? -_netTotal : _netTotal;

    final opSeq = await LocalDb.instance.nextOpSeq();
    await LocalDb.instance.insertPendingOp(
      opSeq: opSeq, opType: opType,
      userId: user['user_id'] as int,
      body: body,
      affectedAccId: widget.accId,
      delta: delta,
    );
    // Mirror immediately into the `invoices` table with state=0 so the
    // user sees their just-saved invoice in InvoicesScreen and gets
    // an origin badge in the statement BEFORE the push completes.
    // After the push lands, SyncService rewrites the temp negative
    // oper_id to the real server one and flips state to 1.
    final deviceUuid = await AuthService.instance.deviceUuid();
    await LocalDb.instance.insertLocalInvoice(
      tempOperId: -opSeq,
      body: body,
      deviceUuid: deviceUuid,
      userId: user['user_id'] as int,
      userName: user['display_name'] as String?,
      isReturn: widget.isReturn,
      refrenceId: '$deviceUuid-$opSeq',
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
          Expanded(child: Text(
              widget.isReturn ? 'تمّ حفظ المرتجع' : 'تمّت الفاتورة')),
        ]),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('العميل: ${widget.amName}'),
            const SizedBox(height: 4),
            Text('الصافي: ${_netTotal.toStringAsFixed(2)} (${_lines.length} بنود)',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('سيُرفع تلقائياً عند توفّر الشبكة',
                style: TextStyle(fontSize: 12, color: Colors.black54)),
          ],
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              // Close the success dialog first
              Navigator.of(ctx).pop();
              // Use PrintService for enhanced printing with preview
              await PrintService.instance.printInvoice(
                context: context,
                type: widget.isReturn ? 'return' : 'invoice',
                body: body,
                customerName: widget.amName,
                createdByName: user['display_name'] as String?,
              );
            },
            icon: const Icon(Icons.print_outlined),
            label: const Text('طباعة'),
          ),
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
      // PopScope intercepts the back gesture/button so the user can't
      // silently lose lines they typed. We only block when there's actual
      // unsaved data — empty form pops normally without prompting.
      child: PopScope(
        canPop: _lines.isEmpty,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          final ctx = context;
          final ok = await showDialog<bool>(
            context: ctx,
            builder: (dctx) => AlertDialog(
              title: const Text('تجاهل الفاتورة؟'),
              content: Text(
                _lines.length == 1
                    ? 'لديك بند واحد لم يُحفظ. الخروج الآن سيُلغي الفاتورة.'
                    : 'لديك ${_lines.length} بنود لم تُحفظ. الخروج الآن سيُلغي الفاتورة.',
                style: const TextStyle(fontSize: 13.5),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dctx).pop(false),
                  child: const Text('متابعة التحرير'),
                ),
                FilledButton.tonal(
                  style: FilledButton.styleFrom(
                      foregroundColor: Colors.red.shade700),
                  onPressed: () => Navigator.of(dctx).pop(true),
                  child: const Text('تجاهل'),
                ),
              ],
            ),
          );
          if (ok == true && mounted) Navigator.of(ctx).pop();
        },
        child: Scaffold(
          appBar: AppBar(title: Text(
              widget.isReturn ? 'مرتجع جديد' : 'فاتورة جديدة')),
          body: SafeArea(
            child: Column(
              children: [
                _customerHeader(),
                if (_customerDiscMode == 'periodic' && !widget.isReturn)
                  _periodicNotice(),
                if (_customerDiscMode == 'immediate' &&
                    (_customerDiscRate ?? 0) > 0 &&
                    !widget.isReturn)
                  _immediateDiscNotice(),
                _topMeta(),
                const Divider(height: 1),
                Expanded(
                  child: _lines.isEmpty ? _emptyLines() : _linesList(),
                ),
                const Divider(height: 1),
                _footer(),
              ],
            ),
          ),
          floatingActionButton: FloatingActionButton.extended(
            onPressed: _busy ? null : _addLine,
            icon: const Icon(Icons.add),
            label: const Text('بند'),
          ),
        ),
      ),
    );
  }

  Widget _customerHeader() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      color: Colors.blue.shade50,
      child: Row(
        children: [
          Icon(Icons.person, color: Colors.blue.shade700),
          const SizedBox(width: 8),
          Expanded(
            child: Text(widget.amName,
                style: const TextStyle(
                    fontSize: 16, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  /// Banner shown for customers in 'periodic' discount mode. Reminds the
  /// operator that the per-piece discount accumulates separately —
  /// matches the web's hint shown beneath the customer picker on
  /// /invoice/new.
  Widget _periodicNotice() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      color: Colors.amber.shade50,
      child: Row(children: [
        Icon(Icons.info_outline, size: 16, color: Colors.amber.shade800),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            'هذا العميل في نمط الخصم الدوري — لا يُطبَّق الخصم على الفاتورة. '
            'يتراكم ويُسوّى بسند "خصم مسموح به" دوري.',
            style: TextStyle(
                fontSize: 11.5, color: Colors.amber.shade900, height: 1.4),
          ),
        ),
      ]),
    );
  }

  /// Banner for immediate-mode customers — shows the per-piece rate
  /// in effect so the operator knows the auto-fill is intentional.
  Widget _immediateDiscNotice() {
    final rate = _customerDiscRate ?? 0;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: Colors.green.shade50,
      child: Row(children: [
        Icon(Icons.percent, size: 14, color: Colors.green.shade800),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            'خصم تلقائي: ${rate.toStringAsFixed(2)} لكل قطعة (يُحسب أوّل بأوّل)',
            style: TextStyle(
                fontSize: 11, color: Colors.green.shade900),
          ),
        ),
      ]),
    );
  }

  Widget _topMeta() {
    final d = _date;
    final dateStr =
        '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Date picker row.
          InkWell(
            onTap: _busy ? null : () => _pickDate(isDue: false),
            child: Row(children: [
              const Icon(Icons.calendar_today, size: 18),
              const SizedBox(width: 8),
              const Text('التاريخ: ', style: TextStyle(color: Colors.black54)),
              Text(dateStr),
              const Spacer(),
              const Icon(Icons.edit, size: 14, color: Colors.grey),
            ]),
          ),
          // Payment type toggle (sales only). Returns are always cash-equivalent.
          if (!widget.isReturn) ...[
            const SizedBox(height: 8),
            Row(children: [
              const Icon(Icons.payments_outlined, size: 18),
              const SizedBox(width: 8),
              const Text('نوع الدفع: ', style: TextStyle(color: Colors.black54)),
              ChoiceChip(
                label: const Text('نقدي'),
                selected: _operType == 'cash',
                onSelected: _busy ? null
                    : (_) => setState(() { _operType = 'cash'; _dueDate = null; }),
              ),
              const SizedBox(width: 6),
              ChoiceChip(
                label: const Text('آجل'),
                selected: _operType == 'credit',
                onSelected: _busy ? null
                    : (_) => setState(() => _operType = 'credit'),
              ),
            ]),
            // Due date row — only for credit.
            if (_operType == 'credit') ...[
              const SizedBox(height: 8),
              InkWell(
                onTap: _busy ? null : () => _pickDate(isDue: true),
                child: Row(children: [
                  const Icon(Icons.event, size: 18, color: Colors.orange),
                  const SizedBox(width: 8),
                  const Text('الاستحقاق: ', style: TextStyle(color: Colors.black54)),
                  Text(_dueDate == null
                      ? 'اضغط للاختيار'
                      : '${_dueDate!.day.toString().padLeft(2, '0')}/${_dueDate!.month.toString().padLeft(2, '0')}/${_dueDate!.year}',
                      style: TextStyle(
                          color: _dueDate == null
                              ? Colors.orange.shade700
                              : Colors.black87)),
                  const Spacer(),
                  const Icon(Icons.edit, size: 14, color: Colors.grey),
                ]),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _emptyLines() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.shopping_cart_outlined, size: 64, color: Colors.grey.shade400),
            const SizedBox(height: 16),
            Text('لا توجد بنود',
                style: TextStyle(color: Colors.grey.shade600)),
            const SizedBox(height: 8),
            Text('اضغط زرّ + لإضافة بند',
                style: TextStyle(color: Colors.grey.shade500, fontSize: 12)),
          ],
        ),
      ),
    );
  }

  Widget _linesList() {
    return ListView.separated(
      itemCount: _lines.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, i) {
        final l = _lines[i];
        return Dismissible(
          key: ValueKey('line-${l.itemId}-$i'),
          direction: DismissDirection.endToStart,
          background: Container(
            color: Colors.red.shade400,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: const Icon(Icons.delete, color: Colors.white),
          ),
          onDismissed: (_) => _removeLine(i),
          child: ListTile(
            title: Text(l.itemName),
            subtitle: Text(
              '${l.qty.toStringAsFixed(l.qty == l.qty.roundToDouble() ? 0 : 2)} '
              '× ${l.price.toStringAsFixed(2)}',
            ),
            trailing: Text(l.gross.toStringAsFixed(2),
                style: const TextStyle(fontWeight: FontWeight.bold)),
            onTap: () => _editLine(i),
          ),
        );
      },
    );
  }

  Widget _footer() {
    return Container(
      padding: const EdgeInsets.all(12),
      color: Colors.grey.shade50,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _invoiceDiscCtl,
                  decoration: const InputDecoration(
                    labelText: 'خصم على الفاتورة',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                  ],
                  onChanged: (_) => setState(() {}),
                  enabled: !_busy,
                ),
              ),
              const SizedBox(width: 16),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text('الصافي',
                      style: TextStyle(fontSize: 12, color: Colors.grey.shade700)),
                  Text(_netTotal.toStringAsFixed(2),
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.bold)),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _notesCtl,
            decoration: const InputDecoration(
              labelText: 'ملاحظات (اختياري)',
              isDense: true,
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
          const SizedBox(height: 8),
          ElevatedButton.icon(
            onPressed: _busy ? null : _save,
            icon: _busy
                ? const SizedBox(
                    width: 18, height: 18,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.check),
            label: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text(_busy ? 'جاري الحفظ...' : 'حفظ',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Item picker dialog ──────────────────────────────────────────────

class _ItemPickerDialog extends StatefulWidget {
  /// When non-null, the dialog opens in edit mode pre-populated with
  /// the existing line; saving returns a fresh _Line so the caller
  /// can replace the index.
  final _Line? initial;

  /// Customer being invoiced — used to look up "last price this
  /// customer paid for this item" so we can pre-fill the price field
  /// instead of falling back to the catalog default.
  final int accId;

  const _ItemPickerDialog({required this.accId, this.initial});

  @override
  State<_ItemPickerDialog> createState() => _ItemPickerDialogState();
}

class _ItemPickerDialogState extends State<_ItemPickerDialog> {
  final _searchCtl = TextEditingController();
  final _qtyCtl = TextEditingController();
  final _priceCtl = TextEditingController();
  Map<String, Object?>? _selected;
  List<Map<String, Object?>> _matches = const [];

  /// Cached last-sale info for the currently-selected item — drives
  /// the "آخر سعر بيع: X · YYYY/MM/DD" hint shown under the price
  /// field. Null = no prior sale of this item to this customer.
  double? _lastPrice;
  int?    _lastDateInt;

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    if (init != null) {
      _selected = {
        'item_id': init.itemId, 'type_id': init.typeId,
        'unit_id': init.unitId, 'unit_data_id': init.unitDataId,
        'unit_name': init.unitName, 'unit_convert': init.unitConvert,
        'item_code': init.itemCode, 'item_name': init.itemName,
        'price': init.price,
      };
      _qtyCtl.text = init.qty.toString();
      _priceCtl.text = init.price.toStringAsFixed(2);
      // Edit mode: look up the historical last price for the hint
      // (we don't override the existing line's price).
      _loadLastPrice(init.itemId, autofill: false);
    }
    _searchCtl.addListener(_onSearch);
  }

  /// Look up `customer_item_last_prices` for (widget.accId, itemId).
  /// `autofill: true` (called when picking a new item) overwrites the
  /// price field; `autofill: false` (edit mode) only populates the
  /// hint. The hint is shown either way when a prior price exists.
  Future<void> _loadLastPrice(int itemId, {required bool autofill}) async {
    final row = await LocalDb.instance.lastPriceFor(widget.accId, itemId);
    if (!mounted) return;
    if (row == null) {
      setState(() { _lastPrice = null; _lastDateInt = null; });
      return;
    }
    final price = (row['price'] as num?)?.toDouble() ?? 0;
    final date  = (row['date_int'] as num?)?.toInt();
    setState(() {
      _lastPrice = price;
      _lastDateInt = date;
      if (autofill && price > 0) {
        _priceCtl.text = price.toStringAsFixed(2);
      }
    });
  }

  @override
  void dispose() {
    _searchCtl.dispose();
    _qtyCtl.dispose();
    _priceCtl.dispose();
    super.dispose();
  }

  Future<void> _onSearch() async {
    final q = _searchCtl.text.trim();
    if (q.length < 2) {
      setState(() => _matches = const []);
      return;
    }
    final dbi = await LocalDb.instance.db;
    final rows = await dbi.query(
      'items',
      where: 'item_name LIKE ? OR item_code LIKE ?',
      whereArgs: ['%$q%', '%$q%'],
      orderBy: 'item_code',
      limit: 30,
    );
    if (!mounted) return;
    setState(() => _matches = rows);
  }

  void _select(Map<String, Object?> row) {
    setState(() {
      _selected = row;
      _matches = const [];
      _searchCtl.text = '';
      // Provisional fill: catalog price. _loadLastPrice below may
      // overwrite this with the customer's last paid price (which is
      // what the salesperson actually wants 90% of the time).
      if (_priceCtl.text.isEmpty) {
        _priceCtl.text = ((row['price'] as num?)?.toDouble() ?? 0).toStringAsFixed(2);
      }
      if (_qtyCtl.text.isEmpty) _qtyCtl.text = '1';
      _lastPrice = null;
      _lastDateInt = null;
    });
    final itemId = (row['item_id'] as num?)?.toInt() ?? 0;
    if (itemId > 0) {
      _loadLastPrice(itemId, autofill: true);
    }
  }

  /// Convert int date YYYYMMDD → "YYYY/MM/DD" for the last-price hint.
  String _fmtDateInt(int d) {
    if (d <= 0) return '';
    final y = d ~/ 10000;
    final m = (d ~/ 100) % 100;
    final day = d % 100;
    return '$y/${m.toString().padLeft(2, '0')}/${day.toString().padLeft(2, '0')}';
  }

  void _confirm() {
    final s = _selected;
    if (s == null) return;
    final qty = double.tryParse(_qtyCtl.text.replaceAll(',', '.')) ?? 0;
    final price = double.tryParse(_priceCtl.text.replaceAll(',', '.')) ?? 0;
    if (qty <= 0 || price < 0) return;
    Navigator.of(context).pop(_Line(
      itemId: s['item_id'] as int,
      typeId: s['type_id'] as int,
      unitId: s['unit_id'] as int,
      unitDataId: s['unit_data_id'] as int,
      unitName: (s['unit_name'] as String?) ?? '',
      unitConvert: (s['unit_convert'] as num?)?.toDouble() ?? 1,
      itemCode: (s['item_code'] as String?) ?? '',
      itemName: s['item_name'] as String,
      qty: qty, price: price,
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Text(widget.initial == null ? 'إضافة بند' : 'تعديل بند',
                        style: const TextStyle(
                            fontSize: 18, fontWeight: FontWeight.bold)),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              if (_selected == null)
                _searchPanel()
              else
                _detailsPanel(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _searchPanel() {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          TextField(
            controller: _searchCtl,
            decoration: const InputDecoration(
              hintText: 'ابحث عن صنف بالاسم أو الكود',
              prefixIcon: Icon(Icons.search),
              border: OutlineInputBorder(),
            ),
            autofocus: true,
          ),
          const SizedBox(height: 8),
          if (_matches.isEmpty && _searchCtl.text.length < 2)
            Padding(
              padding: const EdgeInsets.all(20),
              child: Text('اكتب حرفين على الأقل لبدء البحث',
                  style: TextStyle(color: Colors.grey.shade600)),
            )
          else
            SizedBox(
              height: 280,
              child: ListView.separated(
                itemCount: _matches.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final r = _matches[i];
                  final price = (r['price'] as num?)?.toDouble() ?? 0;
                  return ListTile(
                    dense: true,
                    title: Text(r['item_name'] as String),
                    subtitle: Text('كود: ${r['item_code']} · ${(r['unit_name'] as String?) ?? ''}'),
                    trailing: Text(price.toStringAsFixed(2),
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    onTap: () => _select(r),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _detailsPanel() {
    final s = _selected!;
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.blue.shade50,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(s['item_name'] as String,
                    style: const TextStyle(fontWeight: FontWeight.bold)),
                Text('كود: ${s['item_code']}',
                    style: const TextStyle(fontSize: 12, color: Colors.black54)),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _qtyCtl,
                  decoration: const InputDecoration(
                    labelText: 'الكمية',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                  ],
                  autofocus: true,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _priceCtl,
                  decoration: const InputDecoration(
                    labelText: 'السعر',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                  ],
                ),
              ),
            ],
          ),
          // "Last sale" hint under the price row — only shows when
          // we have a cached prior sale of this item to this customer.
          // Tap to reuse: copies the historical price into the field
          // (handy if the user already started typing a custom value
          // and wants to revert).
          if (_lastPrice != null && _lastPrice! > 0) ...[
            const SizedBox(height: 6),
            InkWell(
              onTap: () {
                setState(() {
                  _priceCtl.text = _lastPrice!.toStringAsFixed(2);
                });
              },
              borderRadius: BorderRadius.circular(6),
              child: Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF7E0),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0xFFFFD54F)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.history, size: 16,
                        color: Color(0xFF8D6E00)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'آخر سعر بيع لهذا العميل: ${_lastPrice!.toStringAsFixed(2)}'
                        '${_lastDateInt != null && _lastDateInt! > 0 ? ' · ${_fmtDateInt(_lastDateInt!)}' : ''}',
                        style: const TextStyle(
                            fontSize: 12.5,
                            color: Color(0xFF8D6E00),
                            fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              TextButton(
                onPressed: () => setState(() => _selected = null),
                child: const Text('تغيير الصنف'),
              ),
              const Spacer(),
              ElevatedButton.icon(
                onPressed: _confirm,
                icon: const Icon(Icons.check),
                label: const Text('إضافة'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
