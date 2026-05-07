import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import 'login_screen.dart';

const _kPrefsKey = 'server_url_runtime';

/// First-launch (and re-configurable) server URL screen. Lets the
/// customer enter the IP/port of their Tafaseel office machine
/// without rebuilding the APK. The chosen value persists in
/// shared_preferences and is hydrated on app boot via
/// AppConfig.hydrateRuntime().
class ServerSettingsScreen extends StatefulWidget {
  /// Whether the app already has a working URL — drives the back arrow
  /// and the snackbar tone. On the very first launch (`firstRun=true`)
  /// the user has to set a URL before the app can do anything.
  final bool firstRun;
  const ServerSettingsScreen({super.key, this.firstRun = false});

  @override
  State<ServerSettingsScreen> createState() => _ServerSettingsScreenState();
}

class _ServerSettingsScreenState extends State<ServerSettingsScreen> {
  final _ctl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctl.text = AppConfig.serverUrl;
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    var v = _ctl.text.trim();
    if (v.isEmpty) {
      setState(() => _error = 'العنوان مطلوب');
      return;
    }
    // Auto-prefix http:// when the user pastes a bare IP.
    if (!v.startsWith('http://') && !v.startsWith('https://')) {
      v = 'http://$v';
    }
    // Strip trailing slash for cleaner URL composition.
    if (v.endsWith('/')) v = v.substring(0, v.length - 1);
    setState(() { _busy = true; _error = null; });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPrefsKey, v);
    AppConfig.setRuntimeServerUrl(v);
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('تمّ الحفظ: $v'),
      duration: const Duration(seconds: 2),
    ));
    if (widget.firstRun) {
      // First launch — there's no underlying route to pop back to.
      // Replace the root with the login screen.
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => const LoginScreen()),
      );
    } else {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('إعدادات السيرفر'),
          automaticallyImplyLeading: !widget.firstRun,
        ),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Hero icon + title
                Container(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Column(children: [
                    Container(
                      width: 72, height: 72,
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(Icons.dns,
                          size: 36, color: Colors.blue.shade700),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      widget.firstRun
                          ? 'الإعداد الأوّل'
                          : 'تعديل عنوان السيرفر',
                      style: const TextStyle(
                          fontSize: 19, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'أدخل عنوان جهاز الخادم — ستحتاج إليه مرّة واحدة فقط',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: Colors.grey.shade600, fontSize: 13),
                    ),
                  ]),
                ),
                const SizedBox(height: 12),
                Text('عنوان السيرفر',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Colors.grey.shade700)),
                const SizedBox(height: 6),
                TextField(
                  controller: _ctl,
                  textDirection: TextDirection.ltr,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    hintText: 'http://192.168.1.100:5000',
                    hintTextDirection: TextDirection.ltr,
                    prefixIcon: const Icon(Icons.link, size: 18),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10)),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 14),
                    errorText: _error,
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.amber.shade50,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.amber.shade200),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.lightbulb_outline,
                          size: 16, color: Colors.amber.shade800),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'اسأل المسؤول عن عنوان IP لجهاز الكمبيوتر '
                          'الذي يعمل عليه التطبيق + رقم المنفذ '
                          '(عادة 5000). مثال: 192.168.1.100:5000',
                          style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.amber.shade900,
                              height: 1.5),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _busy ? null : _save,
                  icon: _busy
                      ? const SizedBox(
                          width: 16, height: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.check),
                  label: const Text('حفظ ومتابعة'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One-shot helper to hydrate the runtime URL from shared_preferences
/// at app boot. Returns true if a saved URL was applied.
Future<bool> hydrateServerUrl() async {
  final prefs = await SharedPreferences.getInstance();
  final saved = prefs.getString(_kPrefsKey);
  if (saved != null && saved.isNotEmpty) {
    AppConfig.setRuntimeServerUrl(saved);
    return true;
  }
  return false;
}
