/// Static configuration. Reads can be overridden at build time via
/// `--dart-define=SERVER_URL=...` and at runtime via the in-app
/// "إعدادات السيرفر" screen (stored in shared_preferences).
class AppConfig {
  /// Build-time default. Override with --dart-define=SERVER_URL=... or
  /// runtime via Settings. The runtime value takes priority over this
  /// constant when set.
  static const String _buildTimeUrl = String.fromEnvironment(
    'SERVER_URL',
    defaultValue: 'http://192.168.1.1:5000',
  );

  /// Runtime override — set by the user via the settings screen on
  /// first launch. Mutable; changes take effect on the next API call.
  static String? _runtimeUrl;

  static String get serverUrl => _runtimeUrl ?? _buildTimeUrl;

  static void setRuntimeServerUrl(String url) {
    final clean = url.trim();
    _runtimeUrl = clean.isEmpty ? null : clean;
  }

  /// All mobile traffic is gated behind this prefix on the Flask side.
  /// Keeping it on a versioned path lets us land breaking server changes
  /// without forcing every device to upgrade in lockstep.
  static const String apiPrefix = '/api/mobile/v1';

  static String urlFor(String path) {
    final p = path.startsWith('/') ? path : '/$path';
    return '$serverUrl$apiPrefix$p';
  }

  /// Bumped on schema changes — drives sqflite onUpgrade migrations.
  /// v2: adds cached_pdfs (offline server-PDF cache).
  /// v3: adds invoices + invoice_lines (mirror of myoper_head + myfat_det
  ///     with origin tracking — patterned after the legacy mob2
  ///     `api_oper_head` / `api_fat_det` tables).
  /// v4: adds app_settings (server-synced branding + print style/labels
  ///     so the native PDF renderer matches the web's Playwright output
  ///     and stays in lockstep with /invoice-settings + /statement-settings).
  /// v5: adds discount_mode to customer_defaults so the mobile invoice
  ///     screen can replicate the web's per-customer immediate-vs-periodic
  ///     discount behaviour (periodic customers get no per-line discount;
  ///     instead the operator issues a "خصم مسموح به" sanad).
  /// v6: adds customer_item_last_prices — last sale price + date per
  ///     (acc_id, item_id) pair. The invoice screen reads this when
  ///     the salesperson picks an item and pre-fills the price field
  ///     with whatever this customer last paid for it.
  static const int dbVersion = 6;
}
