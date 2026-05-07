import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'package:http/http.dart' as http;

import '../config.dart';

/// Errors the UI cares about. We surface only what's actionable —
/// network down vs. server down vs. validation vs. auth — so screens
/// can render the right message without parsing strings.
class ApiException implements Exception {
  final String code;
  final int? status;
  final String message;
  final Map<String, dynamic>? body;
  ApiException(this.code, this.message, {this.status, this.body});
  @override
  String toString() => 'ApiException($code, status=$status): $message';
}

class ApiClient {
  ApiClient._();
  static final ApiClient instance = ApiClient._();

  /// Default timeout for short requests (login, ops, status). 30s
  /// covers SQL Server worst-case for a single SP call.
  static const Duration _timeout = Duration(seconds: 30);

  /// Snapshot timeout. The full snapshot ships customers + items +
  /// invoices + lines + statements as one payload; on production-sized
  /// DBs (1500+ customers, 1000+ items, 30000+ invoice lines) the
  /// JSON serialization + transfer over a slow link can run 1-2 min.
  /// Bumped from the default 30s so the first-run sync doesn't time
  /// out before the bytes arrive.
  static const Duration _snapshotTimeout = Duration(minutes: 3);

  Future<Map<String, dynamic>> login({
    required String username,
    required String password,
    required String deviceUuid,
    String? deviceName,
  }) async {
    final body = jsonEncode({
      'username': username,
      'password': password,
      'device_uuid': deviceUuid,
      if (deviceName != null) 'device_name': deviceName,
    });
    return _request(
      method: 'POST',
      path: '/auth/login',
      body: body,
      authToken: null,  // login is the only unauthenticated endpoint
    );
  }

  Future<Map<String, dynamic>> me({required String token}) async {
    return _request(method: 'GET', path: '/auth/me', authToken: token);
  }

  Future<void> logout({required String token}) async {
    await _request(method: 'POST', path: '/auth/logout', authToken: token);
  }

  /// Phase-0 server returns a full snapshot regardless of `since`. The
  /// param is wired so Phase-2 server delta semantics can land without
  /// a client release.
  Future<Map<String, dynamic>> snapshot({
    required String token,
    String? since,
    int sinceOperId = 0,
    bool metaOnly = false,
  }) async {
    final params = <String, String>{};
    if (since != null && since.isNotEmpty) params['since'] = since;
    if (sinceOperId > 0) params['since_oper_id'] = sinceOperId.toString();
    if (metaOnly) params['meta_only'] = '1';
    final qs = params.isEmpty
        ? ''
        : '?' + params.entries.map((e) => '${e.key}=${e.value}').join('&');
    return _request(
      method: 'GET',
      path: '/sync/snapshot$qs',
      authToken: token,
      timeout: metaOnly ? _timeout : _snapshotTimeout,
    );
  }

  /// Row-level delta sync via SQL Server rowversion columns.
  ///
  /// Pass the four hex-encoded watermarks from the previous response.
  /// Empty/null on first sync ⇒ server returns full payload.
  /// Non-null ⇒ server returns ONLY rows whose rowversion exceeds the
  /// watermark — including edits to existing rows that legacy oper_id
  /// watermarks miss.
  Future<Map<String, dynamic>> snapshotV2({
    required String token,
    String? sinceAcc,
    String? sinceAm,
    String? sinceItem,
    String? sinceOper,
  }) async {
    final params = <String, String>{};
    if (sinceAcc  != null && sinceAcc.isNotEmpty)  params['since_acc']  = sinceAcc;
    if (sinceAm   != null && sinceAm.isNotEmpty)   params['since_am']   = sinceAm;
    if (sinceItem != null && sinceItem.isNotEmpty) params['since_item'] = sinceItem;
    if (sinceOper != null && sinceOper.isNotEmpty) params['since_oper'] = sinceOper;
    final qs = params.isEmpty
        ? ''
        : '?' + params.entries.map((e) => '${e.key}=${e.value}').join('&');
    return _request(
      method: 'GET',
      path: '/sync/snapshot/v2$qs',
      authToken: token,
      // First sync (no watermarks) can be 5-10MB on production DBs.
      // Delta calls are typically <100KB so they fit in 30s no problem,
      // but we share the long ceiling for code simplicity.
      timeout: _snapshotTimeout,
    );
  }

  /// Per-batch sync for a list of customer accounts. Returns each
  /// customer's statement + invoices + lines for those acc_ids only.
  /// Mobile loops through customers in batches of 50 to fill the
  /// statement cache after a meta-only sync, with visible progress
  /// per batch. Failure of one batch leaves earlier batches' caches
  /// intact — caller can retry the failed batch independently.
  Future<Map<String, dynamic>> customersBulk({
    required String token,
    required List<int> accIds,
    int sinceOperId = 0,
  }) async {
    if (accIds.isEmpty) {
      return {'customers': [], 'statements': {},
              'invoices': [], 'invoice_lines': []};
    }
    final ids = accIds.join(',');
    final params = <String, String>{'ids': ids};
    if (sinceOperId > 0) params['since_oper_id'] = sinceOperId.toString();
    final qs = '?' + params.entries.map((e) => '${e.key}=${e.value}').join('&');
    return _request(
      method: 'GET',
      path: '/sync/customers-bulk$qs',
      authToken: token,
      // Each batch is small (~200KB on production DBs) so the default
      // 30 s timeout is plenty.
      timeout: _timeout,
    );
  }

  // ── Operations (Phase 3 will use these) ──────────────────────────

  Future<Map<String, dynamic>> postOp({
    required String token,
    required String opType,            // invoice|return|collection|customer
    required String deviceUuid,
    required int opSeq,
    required Map<String, dynamic> body,
  }) async {
    return _request(
      method: 'POST',
      path: '/ops/$opType',
      body: jsonEncode(body),
      authToken: token,
      extraHeaders: {
        'X-Device-UUID': deviceUuid,
        'X-Op-Seq': opSeq.toString(),
      },
    );
  }

  Future<Map<String, dynamic>> opStatus({
    required String token,
    int fromSeq = 0,
  }) async {
    return _request(
      method: 'GET',
      path: '/ops/status?from_seq=$fromSeq',
      authToken: token,
    );
  }

  /// Fetches a customer statement (movements + totals) for a date range.
  /// `from` / `to` are YYYYMMDD ints; either may be 0 to mean "no bound".
  Future<Map<String, dynamic>> customerStatement({
    required String token,
    required int accId,
    int from = 0,
    int to = 0,
  }) async {
    return _request(
      method: 'GET',
      path: '/customer/$accId/statement?from=$from&to=$to',
      authToken: token,
    );
  }

  /// Fetches invoice header + lines as JSON. Used when we want to
  /// render the PDF locally (e.g. from a re-print of a pending op
  /// where the server may be unreachable).
  Future<Map<String, dynamic>> invoiceData({
    required String token,
    required int operId,
  }) async {
    return _request(
      method: 'GET',
      path: '/invoice/$operId/data',
      authToken: token,
    );
  }

  // ── core ──────────────────────────────────────────────────────────

  Future<Map<String, dynamic>> _request({
    required String method,
    required String path,
    String? body,
    String? authToken,
    Map<String, String>? extraHeaders,
    Duration? timeout,
  }) async {
    final url = Uri.parse(AppConfig.urlFor(path));
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json; charset=utf-8',
      if (authToken != null) 'Authorization': 'Bearer $authToken',
      ...?extraHeaders,
    };
    final to = timeout ?? _timeout;
    dev.log('[http] $method $url', name: 'tafaseel');
    http.Response resp;
    try {
      switch (method) {
        case 'GET':
          resp = await http.get(url, headers: headers).timeout(to);
          break;
        case 'POST':
          resp = await http
              .post(url, headers: headers, body: body)
              .timeout(to);
          break;
        default:
          throw ApiException('unsupported_method', method);
      }
      dev.log('[http] $method $url -> ${resp.statusCode} (${resp.bodyBytes.length} bytes)', name: 'tafaseel');
    } on TimeoutException {
      dev.log('[http] timeout on $url', name: 'tafaseel');
      throw ApiException('timeout', 'تجاوز الوقت المسموح');
    } on http.ClientException catch (e) {
      dev.log('[http] ClientException: ${e.message}', name: 'tafaseel');
      throw ApiException('network', e.message);
    } catch (e, st) {
      dev.log('[http] unexpected $e', name: 'tafaseel', error: e, stackTrace: st);
      throw ApiException('network', e.toString());
    }

    Map<String, dynamic>? parsed;
    try {
      if (resp.body.isNotEmpty) {
        parsed = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
      }
    } catch (_) {
      // Non-JSON response — surface the raw text in the error path.
    }

    if (resp.statusCode == 200) return parsed ?? {};
    if (resp.statusCode == 401) {
      throw ApiException('unauthorized', 'انتهت الجلسة، أعد تسجيل الدخول',
          status: 401, body: parsed);
    }
    if (resp.statusCode == 400) {
      throw ApiException(
        'validation',
        (parsed?['message'] as String?) ??
            (parsed?['error'] as String?) ?? 'بيانات غير صالحة',
        status: 400, body: parsed,
      );
    }
    throw ApiException(
      'server_error',
      (parsed?['message'] as String?) ??
          (parsed?['error'] as String?) ?? 'خطأ في الخادم',
      status: resp.statusCode, body: parsed,
    );
  }
}
