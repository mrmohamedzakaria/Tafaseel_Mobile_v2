import 'dart:async';

import 'package:flutter/material.dart';

import '../api/client.dart';
import '../db/local.dart';
import '../services/auth.dart';
import '../services/connectivity.dart';
import '../services/sync.dart';
import 'customer_detail_screen.dart';
import 'items_screen.dart';
import 'login_screen.dart';
import 'new_customer_screen.dart';
import 'invoices_screen.dart';
import 'pending_ops_screen.dart';
import 'server_settings_screen.dart';
import 'user_switcher_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final _searchCtl = TextEditingController();
  Map<String, Object?>? _user;
  List<Map<String, Object?>> _customers = const [];
  Map<int, double> _pendingDeltas = const {};
  int _itemCount = 0;
  int _pendingCount = 0;
  bool _refreshing = false;
  bool _pushing = false;
  bool _isOnline = true;
  String? _error;
  DateTime? _lastSyncAt;
  // Filter state: 'all' | 'owed' | 'credit' | 'settled'. Drives both
  // the chips bar and the LocalDb.searchCustomers query.
  String _filter = 'all';
  // Totals across the FULL customers mirror — independent of the
  // current filter/search, so the strip reflects the whole book.
  double _owedTotal = 0;
  double _creditTotal = 0;
  int _owedCount = 0;
  int _creditCount = 0;
  int _settledCount = 0;
  // First-login "prepare offline" progress (statements for all customers).
  // _prepTotal == 0 means no prep is currently running.
  int _prepDone = 0;
  int _prepTotal = 0;

  StreamSubscription<SyncEvent>? _syncSub;
  StreamSubscription<bool>? _connSub;
  Timer? _pushTimer;
  Timer? _pullTimer;
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadCached();
    _searchCtl.addListener(_onSearchChange);
    // Auto-refresh on any sync event (push completed, snapshot applied,
    // op confirmed) — overlay + counts go stale otherwise.
    _syncSub = SyncService.instance.changes.listen((_) {
      if (mounted) _loadCached();
    });
    // Online state — drives the banner + auto-push on reconnect.
    // Reconnect = transition false→true. We trigger BOTH directions:
    //   • pushPending() — drain anything the user saved offline
    //   • pullSnapshot() — get whatever happened on other devices
    // The push runs first because the user's local edits are the
    // most precious data; we want them safe on the server even if
    // the pull half fails. Both are single-flight inside SyncService.
    // Online state — drives the offline banner + auto-sync on reconnect.
    // Reconnect = transition false→true. We trigger BOTH directions:
    //   • pushPending() — drain anything the user saved offline (local
    //     edits are precious; must land on server first)
    //   • _pullSnapshotSilent() — get whatever happened on other devices
    // Both single-flight inside SyncService; pull is silent and cheap
    // (~1KB on no-change) thanks to rowversion delta sync.
    _isOnline = ConnectivityService.instance.isOnline;
    _connSub = ConnectivityService.instance.onlineStream.listen((online) {
      if (!mounted) return;
      final wasOffline = !_isOnline;
      setState(() => _isOnline = online);
      if (online && wasOffline) {
        Future.microtask(() async {
          await _pushPending();
          await _pullSnapshotSilent();
        });
      }
    });
    // Push timer — drains pending ops every 30 s.
    _pushTimer = Timer.periodic(const Duration(seconds: 30), (_) => _pushPending());
    // Pull timer — silent rowversion delta every 2 min while the app
    // is in the foreground. Each call is ~200ms / ~1KB on no-change,
    // so the user never notices it. Keeps the UI fresh without making
    // the user press 🔄.
    _pullTimer = Timer.periodic(const Duration(minutes: 2),
        (_) => _pullSnapshotSilent());
    // Initial kicks: push first (user data has priority), then pull.
    Future.microtask(() async {
      await _pushPending();
      await _pullSnapshotSilent();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // App returns to foreground — push pending ops, then silent pull.
    // Pull is debounced inside SyncService (skips if last successful
    // pull was <30s ago) so opening + resume + timer all stacking up
    // doesn't hammer the server.
    if (state == AppLifecycleState.resumed) {
      Future.microtask(() async {
        await _pushPending();
        await _pullSnapshotSilent();
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _searchCtl.removeListener(_onSearchChange);
    _searchCtl.dispose();
    _syncSub?.cancel();
    _connSub?.cancel();
    _pushTimer?.cancel();
    _pullTimer?.cancel();
    _searchDebounce?.cancel();
    super.dispose();
  }

  Future<void> _loadCached() async {
    final u = await AuthService.instance.currentUser();
    final c = await LocalDb.instance.searchCustomers(
        _searchCtl.text.trim(), filter: _filter);
    final n = await LocalDb.instance.itemCount();
    final deltas = await LocalDb.instance.pendingDeltas();
    final pendCount = await LocalDb.instance.countPushable();
    final lastSync = await SyncService.instance.lastSyncAt();
    final totals = await LocalDb.instance.customerTotals();
    if (!mounted) return;
    setState(() {
      _user = u;
      _customers = c;
      _itemCount = n;
      _pendingDeltas = deltas;
      _pendingCount = pendCount;
      _lastSyncAt = lastSync;
      _owedTotal    = totals.owedTotal;
      _creditTotal  = totals.creditTotal;
      _owedCount    = totals.owedCount;
      _creditCount  = totals.creditCount;
      _settledCount = totals.settledCount;
    });
  }

  String _fmtLastSync() {
    final t = _lastSyncAt;
    if (t == null) return 'لم تتمّ مزامنة بعد';
    final d = DateTime.now().difference(t);
    if (d.inSeconds < 60) return 'آخر مزامنة: الآن';
    if (d.inMinutes < 60) return 'آخر مزامنة: منذ ${d.inMinutes} دقيقة';
    if (d.inHours < 24) return 'آخر مزامنة: منذ ${d.inHours} ساعة';
    return 'آخر مزامنة: منذ ${d.inDays} يوم';
  }

  void _onSearchChange() {
    // 200ms debounce — sqflite is fast but firing on every keystroke
    // creates noticeable jank when the user types quickly. Long enough
    // to coalesce a normal typist's keystrokes, short enough to feel
    // instant when they pause.
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      LocalDb.instance
          .searchCustomers(_searchCtl.text.trim(), filter: _filter)
          .then((c) {
        if (!mounted) return;
        setState(() => _customers = c);
      });
    });
  }

  void _setFilter(String f) {
    if (_filter == f) return;
    setState(() => _filter = f);
    LocalDb.instance
        .searchCustomers(_searchCtl.text.trim(), filter: _filter)
        .then((c) {
      if (!mounted) return;
      setState(() => _customers = c);
    });
  }

  Future<void> _pullSnapshot() async {
    setState(() { _refreshing = true; _error = null; });
    try {
      final r = await SyncService.instance.pullSnapshot();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('تمّت المزامنة: ${r.customerCount} عميل، ${r.itemCount} صنف'),
        duration: const Duration(seconds: 2),
      ));
      await _loadCached();
    } on ApiException catch (e) {
      if (e.code == 'unauthorized') {
        await _onUnauthorized();
        return;
      }
      setState(() => _error = e.message);
    } catch (e) {
      setState(() => _error = 'تعذّرت المزامنة: $e');
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  /// Silent background pull — fires on resume + reconnect + 2-min timer.
  /// Skips entirely if a successful pull happened in the last 30 s
  /// (debounce so stacked triggers don't hammer the server).
  ///
  /// "Silent" = no spinner, no progress text, no SnackBar; the home
  /// view simply refreshes from local DB once new data lands. The user
  /// only notices when something actually changed (counter ticks up,
  /// new customer appears, etc.).
  Future<void> _pullSnapshotSilent() async {
    if (_refreshing) return;
    if (SyncService.instance.isPullDebounced()) return;
    if (!mounted) return;
    try {
      await SyncService.instance.pullSnapshot(silent: true);
      if (mounted) await _loadCached();
    } catch (_) {
      // Background pulls swallow errors silently — the next attempt
      // (timer / resume) will retry. Surfacing every transient network
      // hiccup as an error banner would be UI noise.
    }
  }

  Future<void> _pushPending() async {
    if (_pushing) return;
    setState(() => _pushing = true);
    try {
      await SyncService.instance.pushPending();
    } catch (_) {/* surfaced via _error on the next event */}
    finally {
      if (mounted) {
        setState(() => _pushing = false);
        await _loadCached();
      }
    }
  }

  Future<void> _onUnauthorized() async {
    await AuthService.instance.logoutCurrent();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LoginScreen()),
      (_) => false,
    );
  }

  Future<void> _switchUser() async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const UserSwitcherScreen()),
    );
    if (!mounted) return;
    if (changed == true) await _loadCached();
  }

  Future<void> _openCustomer(Map<String, Object?> c) async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => CustomerDetailScreen(
        amId: c['am_id'] as int,
        accId: c['acc_id'] as int,
      )),
    );
    if (mounted) _loadCached();  // overlay may have changed
  }

  String _fmtBalance(num b) {
    final s = b.abs().toStringAsFixed(2);
    if (b > 0) return 'عليه $s';
    if (b < 0) return 'له $s';
    return '0';
  }

  @override
  Widget build(BuildContext context) {
    final user = _user;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('تفاصيل'),
          actions: [
            _syncStatusChip(),
            if (user != null) _userChip(user),
            IconButton(
              icon: const Icon(Icons.inventory_2_outlined),
              tooltip: 'الأصناف',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const ItemsScreen()),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.receipt_long_outlined),
              tooltip: 'كلّ الفواتير',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const InvoicesScreen()),
              ),
            ),
            IconButton(
              icon: _refreshing
                  ? const SizedBox(
                      width: 18, height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.sync),
              tooltip: 'مزامنة',
              onPressed: _refreshing ? null : _pullSnapshot,
            ),
          ],
        ),
        body: Column(
          children: [
            if (!_isOnline) _offlineBanner(),
            if (_prepTotal > 0) _prepBanner(),
            // Live sync-progress banner — text + percent + bar.
            ValueListenableBuilder<String?>(
              valueListenable: SyncService.instance.progress,
              builder: (_, text, __) {
                if (text == null || text.isEmpty) return const SizedBox.shrink();
                return ValueListenableBuilder<double?>(
                  valueListenable: SyncService.instance.progressPercent,
                  builder: (_, pct, __) {
                    final pctText = pct == null
                        ? ''
                        : ' (${(pct * 100).round()}%)';
                    return Container(
                      width: double.infinity,
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                      color: Colors.blue.shade50,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(children: [
                            Icon(Icons.sync, size: 14,
                                color: Colors.blue.shade700),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text('$text$pctText',
                                  style: TextStyle(
                                      fontSize: 12.5,
                                      color: Colors.blue.shade900,
                                      fontWeight: FontWeight.w600)),
                            ),
                          ]),
                          const SizedBox(height: 6),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: LinearProgressIndicator(
                              value: pct, // null → indeterminate animation
                              minHeight: 5,
                              backgroundColor: Colors.blue.shade100,
                              valueColor: AlwaysStoppedAnimation(
                                  Colors.blue.shade700),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
            _totalsStrip(),
            _searchBar(),
            _filterChips(),
            if (_error != null)
              Container(
                width: double.infinity,
                color: Colors.red.shade50,
                padding: const EdgeInsets.all(10),
                child: Row(children: [
                  Icon(Icons.error_outline,
                      size: 16, color: Colors.red.shade700),
                  const SizedBox(width: 6),
                  Expanded(child: Text(_error!,
                      style: TextStyle(color: Colors.red.shade800,
                                       fontSize: 12.5))),
                ]),
              ),
            _resultMetaRow(),
            const Divider(height: 1),
            Expanded(
              child: _customers.isEmpty &&
                      _searchCtl.text.isEmpty &&
                      _filter == 'all'
                  ? _emptyState()
                  : _customers.isEmpty
                      ? _noSearchResults()
                      : RefreshIndicator(
                          onRefresh: _pullSnapshot,
                          child: ListView.builder(
                            padding: const EdgeInsets.fromLTRB(8, 4, 8, 80),
                            itemCount: _customers.length,
                            itemBuilder: (_, i) =>
                                _customerCard(_customers[i]),
                          ),
                        ),
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _newCustomer,
          icon: const Icon(Icons.person_add),
          label: const Text('عميل جديد'),
        ),
      ),
    );
  }

  // ── Totals strip — shows "إجمالي عليهم" + "إجمالي لهم" across the
  // FULL customers mirror (independent of active filter/search). The
  // numbers here drive the user's mental model of "where's my money".
  Widget _totalsStrip() {
    String fmt(double v) {
      if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(2)} م';
      if (v >= 1000)    return '${(v / 1000).toStringAsFixed(1)} ك';
      return v.toStringAsFixed(0);
    }
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.grey.shade200),
      ),
      child: Row(
        children: [
          Expanded(
            child: _totalsCell(
              icon: Icons.trending_up,
              label: 'مستحقّات',
              value: fmt(_owedTotal),
              count: _owedCount,
              color: Colors.red.shade700,
              bg: Colors.red.shade50,
            ),
          ),
          Container(
            width: 1, height: 36,
            color: Colors.grey.shade200,
            margin: const EdgeInsets.symmetric(horizontal: 4),
          ),
          Expanded(
            child: _totalsCell(
              icon: Icons.trending_down,
              label: 'مدفوعات',
              value: fmt(_creditTotal),
              count: _creditCount,
              color: Colors.green.shade700,
              bg: Colors.green.shade50,
            ),
          ),
          Container(
            width: 1, height: 36,
            color: Colors.grey.shade200,
            margin: const EdgeInsets.symmetric(horizontal: 4),
          ),
          Expanded(
            child: _totalsCell(
              icon: Icons.check_circle_outline,
              label: 'مسدّدون',
              value: '$_settledCount',
              count: -1,
              color: Colors.grey.shade700,
              bg: Colors.grey.shade100,
            ),
          ),
        ],
      ),
    );
  }

  Widget _totalsCell({
    required IconData icon, required String label, required String value,
    required int count, required Color color, required Color bg,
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
        Text(
          value,
          style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
              color: color),
        ),
        if (count >= 0) ...[
          const SizedBox(height: 1),
          Text('$count عميل',
              style: TextStyle(fontSize: 9.5, color: Colors.grey.shade500)),
        ],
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
          hintText: 'بحث: اسم، تليفون، أو كود',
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
            borderSide: BorderSide(color: Colors.blue.shade400, width: 1.5),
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
              Icon(icon, size: 13,
                  color: selected ? Colors.white : color),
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
          chip('all',     'الكلّ',  Icons.people_outline, Colors.blue.shade700),
          chip('owed',    'عليه',   Icons.trending_up,    Colors.red.shade700),
          chip('credit',  'له',     Icons.trending_down,  Colors.green.shade700),
          chip('settled', 'مسدّد',  Icons.check_circle_outline,
                                                          Colors.grey.shade700),
        ],
      ),
    );
  }

  Widget _resultMetaRow() {
    final totalCustomers = _owedCount + _creditCount + _settledCount;
    final shown = _customers.length;
    final filterLabel = switch (_filter) {
      'owed'    => 'عليه',
      'credit'  => 'له',
      'settled' => 'مسدّد',
      _         => '',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            filterLabel.isEmpty
                ? '$shown من $totalCustomers عميل · $_itemCount صنف'
                : '$shown $filterLabel · من $totalCustomers',
            style: TextStyle(color: Colors.grey.shade700, fontSize: 11.5),
          ),
          Text(_fmtLastSync(),
              style: TextStyle(color: Colors.grey.shade500, fontSize: 11)),
        ],
      ),
    );
  }

  Widget _syncStatusChip() {
    if (_pendingCount == 0 && !_pushing) return const SizedBox.shrink();
    final color = _pushing ? Colors.amber : Colors.amber.shade700;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      child: Tooltip(
        message: 'سجلّات قيد الرفع — اضغط للعرض',
        child: InkWell(
          onTap: () async {
            await Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const PendingOpsScreen()));
            if (mounted) _loadCached();
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(children: [
              if (_pushing)
                const SizedBox(
                    width: 12, height: 12,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.white))
              else
                const Icon(Icons.cloud_upload_outlined,
                    size: 14, color: Colors.white),
              const SizedBox(width: 4),
              Text('$_pendingCount',
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12)),
            ]),
          ),
        ),
      ),
    );
  }

  Future<void> _newCustomer() async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const NewCustomerScreen()),
    );
    if (saved == true && mounted) await _loadCached();
  }

  Widget _userChip(Map<String, Object?> user) {
    final name = (user['display_name'] as String?) ??
        (user['username'] as String);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      child: PopupMenuButton<String>(
        tooltip: 'حساب المستخدم',
        onSelected: (v) async {
          switch (v) {
            case 'switch':
              await _switchUser();
              break;
            case 'server':
              await Navigator.of(context).push(
                MaterialPageRoute(
                    builder: (_) => const ServerSettingsScreen()),
              );
              break;
            case 'logout':
              await _confirmLogout();
              break;
          }
        },
        itemBuilder: (_) => [
          PopupMenuItem(
            value: 'switch',
            child: Row(children: const [
              Icon(Icons.switch_account, size: 18),
              SizedBox(width: 8),
              Text('تبديل المستخدم'),
            ]),
          ),
          PopupMenuItem(
            value: 'server',
            child: Row(children: const [
              Icon(Icons.dns, size: 18, color: Colors.blueAccent),
              SizedBox(width: 8),
              Text('إعدادات السيرفر',
                  style: TextStyle(color: Colors.blueAccent)),
            ]),
          ),
          PopupMenuItem(
            value: 'logout',
            child: Row(children: const [
              Icon(Icons.logout, size: 18, color: Colors.redAccent),
              SizedBox(width: 8),
              Text('تسجيل الخروج',
                  style: TextStyle(color: Colors.redAccent)),
            ]),
          ),
        ],
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: Colors.blue.shade400,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            CircleAvatar(
              radius: 13,
              backgroundColor: Colors.white,
              child: Text(
                name.characters.first,
                style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                    color: Colors.blue.shade700),
              ),
            ),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 100),
              child: Text(name,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.arrow_drop_down,
                color: Colors.white, size: 18),
          ]),
        ),
      ),
    );
  }

  Future<void> _confirmLogout() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('تسجيل الخروج'),
        content: Text(
          'هل تريد تسجيل خروج "${(_user?['display_name'] as String?) ?? (_user?['username'] as String? ?? '')}" من هذا الجهاز؟\n'
          '\nسيُحذف رمز الدخول، وستحتاج لإعادة تسجيل الدخول. '
          'العمليّات غير المرفوعة ستبقى محفوظة لحين عودتك.',
          style: const TextStyle(fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('إلغاء'),
          ),
          FilledButton.tonal(
            style: FilledButton.styleFrom(
                foregroundColor: Colors.red.shade700),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('تسجيل الخروج'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _onUnauthorized();
  }

  Widget _prepBanner() {
    final pct = _prepTotal == 0 ? 0.0 : (_prepDone / _prepTotal).clamp(0.0, 1.0);
    return Container(
      width: double.infinity,
      color: Colors.blue.shade700,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const SizedBox(
              width: 14, height: 14,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: Colors.white)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'تحضير الكشوفات للأوفلاين... $_prepDone من $_prepTotal',
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          ]),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: pct,
              minHeight: 3,
              backgroundColor: Colors.white24,
              valueColor: const AlwaysStoppedAnimation(Colors.white),
            ),
          ),
        ],
      ),
    );
  }

  Widget _offlineBanner() {
    return Container(
      width: double.infinity,
      color: Colors.amber.shade700,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          const Icon(Icons.wifi_off, color: Colors.white, size: 18),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'لا يوجد اتصال — العمليّات تُحفظ محلّياً وتُرفع عند عودة الشبكة',
              style: TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Widget _emptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.cloud_download_outlined, size: 64, color: Colors.grey.shade400),
            const SizedBox(height: 16),
            const Text(
              'لا توجد بيانات محلّيّة بعد',
              style: TextStyle(fontSize: 16),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'اضغط زرّ المزامنة لتنزيل العملاء والأصناف من السيرفر',
              style: TextStyle(color: Colors.grey.shade600),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: _refreshing ? null : _pullSnapshot,
              icon: const Icon(Icons.sync),
              label: const Text('مزامنة الآن'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _noSearchResults() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.search_off, size: 56, color: Colors.grey.shade400),
            const SizedBox(height: 12),
            Text(
              'لا يوجد عميل بهذا البحث',
              style: TextStyle(
                  fontSize: 15,
                  color: Colors.grey.shade700,
                  fontWeight: FontWeight.w500),
            ),
            const SizedBox(height: 4),
            Text(
              'جرّب اسم آخر أو امسح البحث',
              style: TextStyle(color: Colors.grey.shade500, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  // ── Customer card — replaces ListTile with a richer Material card.
  // Visual contract:
  //   • Avatar circle on the right (RTL leading) with am_code
  //   • Name + tel stacked
  //   • Balance chip with directional color (red=owes, green=credit)
  //   • Pending badge "قيد المزامنة" appears only when delta != 0
  Widget _customerCard(Map<String, Object?> c) {
    final accId = c['acc_id'] as int;
    final serverBal = (c['balance'] as num?)?.toDouble() ?? 0;
    final delta = _pendingDeltas[accId] ?? 0;
    final effective = serverBal + delta;
    final isOwed = effective > 0;
    final isCredit = effective < 0;
    final balColor = isOwed
        ? Colors.red.shade700
        : (isCredit ? Colors.green.shade700 : Colors.grey.shade600);
    final balBg = isOwed
        ? Colors.red.shade50
        : (isCredit ? Colors.green.shade50 : Colors.grey.shade100);
    final tel = (c['tel'] as String?) ?? '';
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: Colors.grey.shade200, width: 1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _openCustomer(c),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              CircleAvatar(
                radius: 22,
                backgroundColor: Colors.blue.shade50,
                child: Text(
                  '${c['am_code']}',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 11,
                    color: Colors.blue.shade900,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      c['am_name'] as String,
                      style: const TextStyle(
                          fontSize: 14.5, fontWeight: FontWeight.w600),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Row(children: [
                      if (tel.isNotEmpty) ...[
                        Icon(Icons.phone_outlined,
                            size: 11, color: Colors.grey.shade500),
                        const SizedBox(width: 3),
                        Text(tel,
                            style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.grey.shade600)),
                      ],
                      if (delta != 0) ...[
                        if (tel.isNotEmpty) const SizedBox(width: 8),
                        Icon(Icons.schedule,
                            size: 11, color: Colors.amber.shade800),
                        const SizedBox(width: 3),
                        Text('قيد المزامنة',
                            style: TextStyle(
                                fontSize: 10.5,
                                color: Colors.amber.shade900,
                                fontWeight: FontWeight.w500)),
                      ],
                    ]),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: balBg,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      effective == 0
                          ? '0'
                          : effective.abs().toStringAsFixed(2),
                      style: TextStyle(
                        color: balColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 13.5,
                      ),
                    ),
                    Text(
                      isOwed ? 'عليه' : (isCredit ? 'له' : 'مسدد'),
                      style: TextStyle(
                          color: balColor.withOpacity(0.85),
                          fontSize: 9.5,
                          fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
