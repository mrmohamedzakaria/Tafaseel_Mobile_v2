import 'dart:developer' as dev;

import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';

import 'sync.dart';

/// Background-sync glue: registers a periodic WorkManager task that
/// runs even when the app is fully closed. Useful for clearing the
/// pending_ops queue and refreshing the local cache without the
/// employee having to remember to open the app on a network.
///
/// On Android, WorkManager defers work for battery efficiency:
///   • Earliest run is `initialDelay` (we use 1 minute after app start).
///   • Repeats at most every 15 minutes (Android's enforced minimum).
///   • Skipped when device is in Doze and constraints not met.
///
/// We register a single named task (`tafaseelPeriodicSync`) — re-running
/// the registration is a no-op so it's safe to call on every app start.
class BackgroundSync {
  BackgroundSync._();
  static const _taskName = 'tafaseelPeriodicSync';
  static const _uniqueName = 'tafaseel.sync.periodic';

  /// Call once at app startup (after Flutter bindings init).
  static Future<void> bootstrap() async {
    try {
      await Workmanager().initialize(
        _dispatcher,
        // isInDebugMode shows a notification per run — invaluable
        // while wiring this up, noisy in production.
        isInDebugMode: false,
      );
      await Workmanager().registerPeriodicTask(
        _uniqueName, _taskName,
        frequency: const Duration(minutes: 30),
        initialDelay: const Duration(minutes: 1),
        constraints: Constraints(
          networkType: NetworkType.connected,
        ),
        existingWorkPolicy: ExistingWorkPolicy.keep,
        backoffPolicy: BackoffPolicy.exponential,
        backoffPolicyDelay: const Duration(minutes: 1),
      );
      dev.log('[bg] WorkManager task registered ($_uniqueName)',
          name: 'tafaseel');
    } catch (e, st) {
      dev.log('[bg] WorkManager bootstrap failed: $e',
          error: e, stackTrace: st, name: 'tafaseel');
    }
  }

  /// Cancel the periodic task — call on logout so a fresh device
  /// install doesn't keep firing requests with a stale token.
  static Future<void> cancel() async {
    try {
      await Workmanager().cancelByUniqueName(_uniqueName);
    } catch (_) { /* best-effort */ }
  }
}

/// Top-level entry point that WorkManager invokes on the background
/// isolate. Because it runs on a separate isolate, it has NO access
/// to the running app's state — every singleton it reaches is
/// re-instantiated. That's fine here: SyncService re-reads the user
/// token from sqflite on each call.
@pragma('vm:entry-point')
void _dispatcher() {
  Workmanager().executeTask((task, _) async {
    // sqflite + path_provider need bindings even on a background
    // isolate. Without this `getApplicationDocumentsDirectory()`
    // throws "ServicesBinding not initialized".
    WidgetsFlutterBinding.ensureInitialized();
    dev.log('[bg] task=$task starting', name: 'tafaseel');
    try {
      // Push first — uploads any pending operations the user saved
      // while offline. Pulling afterwards picks up the canonical
      // server-side state (oper_ids, balances) of those same ops.
      final pushRes = await SyncService.instance.pushPending();
      dev.log('[bg] push ok=${pushRes.ok} '
              'failed=${pushRes.failed} retried=${pushRes.retried}',
          name: 'tafaseel');
      final pullRes = await SyncService.instance.pullSnapshot();
      dev.log('[bg] pull cust=${pullRes.customerCount} '
              'items=${pullRes.itemCount}', name: 'tafaseel');
      return true;
    } catch (e, st) {
      dev.log('[bg] task failed: $e',
          error: e, stackTrace: st, name: 'tafaseel');
      // Returning false makes WorkManager honor backoffPolicy and
      // retry with exponential delay.
      return false;
    }
  });
}
