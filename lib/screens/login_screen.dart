import 'dart:async';

import 'package:flutter/material.dart';

import '../api/client.dart';
import '../config.dart';
import '../services/auth.dart';
import '../services/sync.dart';
import 'home_screen.dart';
import 'server_settings_screen.dart';

class LoginScreen extends StatefulWidget {
  /// When true, a "تسجيل دخول كمستخدم آخر" entry took us here from the
  /// user-switcher; on success we pop back instead of replacing the
  /// route, so the home screen keeps its stack.
  final bool isAddingUser;
  const LoginScreen({super.key, this.isAddingUser = false});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _userCtl = TextEditingController();
  final _passCtl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _userCtl.dispose();
    _passCtl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final u = _userCtl.text.trim();
    final p = _passCtl.text;
    if (u.isEmpty || p.isEmpty) {
      setState(() => _error = 'الاسم وكلمة السرّ مطلوبان');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      await AuthService.instance.loginAndStore(username: u, password: p);
      // Kick a snapshot pull in the background; not awaited because the
      // home screen does its own offline render of whatever is cached.
      // Errors are deliberately swallowed — the home screen's own pull
      // will surface any sync failure when the user explicitly retries.
      unawaited(SyncService.instance.pullSnapshot().then(
          (_) {}, onError: (_) {}));
      if (!mounted) return;
      if (widget.isAddingUser) {
        Navigator.of(context).pop(true);
      } else {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => const HomeScreen()),
        );
      }
    } on ApiException catch (e) {
      setState(() { _busy = false; _error = e.message; });
    } catch (e) {
      setState(() { _busy = false; _error = 'تعذّر تسجيل الدخول: $e'; });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        // Full-screen gradient backdrop — no AppBar to keep the brand
        // mark central. The "isAddingUser" label appears as a header
        // pill instead, lighter weight than a full title bar.
        body: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: [
                Colors.blue.shade700,
                Colors.blue.shade900,
              ],
            ),
          ),
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Brand block
                      Container(
                        width: 96, height: 96,
                        decoration: BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(0.2),
                              blurRadius: 12,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Icon(Icons.business_center,
                            size: 56, color: Colors.blue.shade700),
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        'تفاصيل',
                        style: TextStyle(
                            fontSize: 28,
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 1.5),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        widget.isAddingUser
                            ? 'إضافة مستخدم على هذا الجهاز'
                            : 'إدارة الفواتير والحسابات',
                        style: TextStyle(
                            fontSize: 13,
                            color: Colors.white.withOpacity(0.85)),
                      ),
                      const SizedBox(height: 32),
                      // Form card
                      Card(
                        elevation: 8,
                        shadowColor: Colors.black.withOpacity(0.3),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            children: [
                              TextField(
                                controller: _userCtl,
                                decoration: InputDecoration(
                                  labelText: 'اسم المستخدم',
                                  prefixIcon:
                                      const Icon(Icons.person_outline),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  filled: true,
                                  fillColor: Colors.grey.shade50,
                                ),
                                enabled: !_busy,
                                textInputAction: TextInputAction.next,
                              ),
                              const SizedBox(height: 14),
                              TextField(
                                controller: _passCtl,
                                decoration: InputDecoration(
                                  labelText: 'كلمة السرّ',
                                  prefixIcon: const Icon(Icons.key_outlined),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  filled: true,
                                  fillColor: Colors.grey.shade50,
                                ),
                                obscureText: true,
                                enabled: !_busy,
                                onSubmitted: (_) => _busy ? null : _submit(),
                              ),
                              if (_error != null) ...[
                                const SizedBox(height: 14),
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: Colors.red.shade50,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                        color: Colors.red.shade200),
                                  ),
                                  child: Row(children: [
                                    Icon(Icons.error_outline,
                                        size: 18,
                                        color: Colors.red.shade700),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        _error!,
                                        style: TextStyle(
                                            color: Colors.red.shade800,
                                            fontSize: 13),
                                      ),
                                    ),
                                  ]),
                                ),
                              ],
                              const SizedBox(height: 20),
                              SizedBox(
                                width: double.infinity,
                                child: FilledButton.icon(
                                  onPressed: _busy ? null : _submit,
                                  style: FilledButton.styleFrom(
                                    backgroundColor: Colors.blue.shade700,
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 14),
                                    shape: RoundedRectangleBorder(
                                      borderRadius:
                                          BorderRadius.circular(10),
                                    ),
                                  ),
                                  icon: _busy
                                      ? const SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                              color: Colors.white))
                                      : const Icon(Icons.login),
                                  label: Text(
                                      _busy
                                          ? 'جاري التسجيل...'
                                          : 'دخول',
                                      style: const TextStyle(
                                          fontSize: 16,
                                          fontWeight: FontWeight.bold)),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      // Server URL pill — small button so the user can
                      // change the server target without re-installing
                      // the APK. Critical for the deployment scenario
                      // where the customer points the app at their own
                      // PC after first install.
                      InkWell(
                        onTap: () async {
                          final changed = await Navigator.of(context).push<bool>(
                            MaterialPageRoute(
                                builder: (_) => const ServerSettingsScreen()),
                          );
                          if (changed == true && mounted) setState(() {});
                        },
                        borderRadius: BorderRadius.circular(20),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 6),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.15),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                                color: Colors.white.withOpacity(0.3)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.dns,
                                  size: 13,
                                  color: Colors.white.withOpacity(0.9)),
                              const SizedBox(width: 6),
                              Text(
                                AppConfig.serverUrl,
                                style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.white.withOpacity(0.9)),
                              ),
                              const SizedBox(width: 4),
                              Icon(Icons.edit,
                                  size: 11,
                                  color: Colors.white.withOpacity(0.7)),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        'الإصدار 2.0 · تطبيق الموبايل',
                        style: TextStyle(
                            fontSize: 11,
                            color: Colors.white.withOpacity(0.6)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
