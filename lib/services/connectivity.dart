import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';

import 'sync.dart';

/// Wraps connectivity_plus so the rest of the app speaks in two states:
/// online or offline. Hides the underlying ConnectivityResult enum
/// (which has 7 cases we don't care about: wifi, mobile, ethernet,
/// vpn, bluetooth, other, none — only "none" is offline for us).
///
/// Side effect: on every offline → online transition we fire a
/// SyncService.pushPending() so anything saved while offline drains
/// immediately. The push engine is single-flight, so this is safe
/// alongside the home screen's 30s timer.
class ConnectivityService {
  ConnectivityService._() {
    _init();
  }
  static final ConnectivityService instance = ConnectivityService._();

  final _ctrl = StreamController<bool>.broadcast();
  Stream<bool> get onlineStream => _ctrl.stream;

  bool _isOnline = true;
  bool get isOnline => _isOnline;

  StreamSubscription<List<ConnectivityResult>>? _sub;

  Future<void> _init() async {
    // First reading — until the listener emits, we want the right
    // initial state for the banner.
    try {
      final initial = await Connectivity().checkConnectivity();
      _isOnline = _isAnyOnline(initial);
    } catch (_) {
      _isOnline = true;  // fail open — better than wrongly showing offline
    }
    _sub = Connectivity().onConnectivityChanged.listen((event) {
      final now = _isAnyOnline(event);
      final transitionedToOnline = !_isOnline && now;
      _isOnline = now;
      _ctrl.add(now);
      if (transitionedToOnline) {
        // Reconnect → drain pending immediately. push is single-flight,
        // safe to fire even if a push is already in motion.
        SyncService.instance.pushPending().then((_) {}, onError: (_) {});
      }
    });
  }

  bool _isAnyOnline(List<ConnectivityResult> states) {
    if (states.isEmpty) return false;
    return states.any((s) => s != ConnectivityResult.none);
  }

  void dispose() {
    _sub?.cancel();
    _ctrl.close();
  }
}
