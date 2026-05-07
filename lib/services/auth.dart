import 'dart:developer' as dev;

import 'package:uuid/uuid.dart';

import '../api/client.dart';
import '../db/local.dart';

/// Multi-user identity service.
///
/// On a shared device several employees can register concurrently; the
/// active one is whichever `users` row has `is_active=1`. Switching is
/// `setActiveUser(...)` — no logout/login round-trip.
class AuthService {
  AuthService._();
  static final AuthService instance = AuthService._();

  static const _kDeviceUuid = 'device_uuid';
  static const _kDeviceName = 'device_name';

  /// Stable device fingerprint (UUID4). Generated once at first call,
  /// stored in device_meta. Survives uninstalls only through OS-level
  /// app-data backup; otherwise a fresh install gets a new uuid (which
  /// is correct — that's a new "device" identity for idempotency).
  Future<String> deviceUuid() async {
    final cached = await LocalDb.instance.getMeta(_kDeviceUuid);
    if (cached != null && cached.isNotEmpty) return cached;
    final fresh = const Uuid().v4();
    await LocalDb.instance.setMeta(_kDeviceUuid, fresh);
    return fresh;
  }

  Future<String?> deviceName() async {
    return LocalDb.instance.getMeta(_kDeviceName);
  }

  Future<void> setDeviceName(String name) async {
    await LocalDb.instance.setMeta(_kDeviceName, name);
  }

  /// Calls Flask login + persists the resulting token. Always sets the
  /// new user as active.
  Future<Map<String, Object?>> loginAndStore({
    required String username,
    required String password,
  }) async {
    dev.log('[auth] loginAndStore start', name: 'tafaseel');
    final uuid = await deviceUuid();
    dev.log('[auth] deviceUuid=$uuid', name: 'tafaseel');
    final dname = await deviceName();
    dev.log('[auth] deviceName=$dname; calling API...', name: 'tafaseel');
    final resp = await ApiClient.instance.login(
      username: username, password: password,
      deviceUuid: uuid, deviceName: dname,
    );
    dev.log('[auth] API resp keys: ${resp.keys.join(",")}', name: 'tafaseel');
    await LocalDb.instance.upsertUser(
      userId:      resp['user_id'] as int,
      username:    resp['username'] as String,
      displayName: resp['display_name'] as String?,
      token:       resp['token'] as String,
      branchId:    (resp['branch_id'] as int?) ?? 0,
      compId:      (resp['comp_id'] as int?) ?? 0,
      makeActive:  true,
    );
    dev.log('[auth] upsert done', name: 'tafaseel');
    final active = await LocalDb.instance.activeUser();
    dev.log('[auth] active user=${active?["username"]}', name: 'tafaseel');
    return active!;
  }

  Future<Map<String, Object?>?> currentUser() {
    return LocalDb.instance.activeUser();
  }

  Future<List<Map<String, Object?>>> registeredUsers() {
    return LocalDb.instance.listUsers();
  }

  Future<void> switchTo(int userId) async {
    await LocalDb.instance.setActiveUser(userId);
  }

  /// Best-effort logout: tells the server to revoke, then deletes the
  /// row. Server failure (offline) doesn't block local cleanup — the
  /// token row is gone either way, and the server-side row will be
  /// garbage-collected on next restart anyway.
  Future<void> logoutCurrent() async {
    final user = await currentUser();
    if (user == null) return;
    final token = user['token'] as String;
    try { await ApiClient.instance.logout(token: token); }
    catch (_) { /* offline / 401 — proceed with local cleanup */ }
    await LocalDb.instance.removeUser(user['user_id'] as int);
    // Promote another registered user to active if any exist.
    final remaining = await LocalDb.instance.listUsers();
    if (remaining.isNotEmpty) {
      await LocalDb.instance.setActiveUser(remaining.first['user_id'] as int);
    }
  }
}
