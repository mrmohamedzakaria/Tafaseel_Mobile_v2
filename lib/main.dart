import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'services/auth.dart';
import 'services/background_sync.dart';
import 'services/connectivity.dart';
import 'screens/home_screen.dart';
import 'screens/login_screen.dart';
import 'screens/server_settings_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Hydrate the runtime server URL FIRST — every other init step
  // (auth, sync, connectivity) ends up making API calls eventually,
  // and they all need to know the right host.
  final hasServerUrl = await hydrateServerUrl();
  // Ensure device_uuid is generated/loaded eagerly so the first login
  // doesn't pay the path_provider hit on the critical path.
  await AuthService.instance.deviceUuid();
  // Touch the connectivity singleton so its OS listener is wired
  // before the first screen renders (the constructor does the bind).
  ConnectivityService.instance;
  // Register the WorkManager periodic-sync task. Idempotent — repeated
  // calls reuse the same registration. Best-effort (logs and ignores
  // failures) so a misconfigured background scheduler can never block
  // the foreground app from starting.
  unawaited(BackgroundSync.bootstrap());
  runApp(TafaseelApp(needsServerSetup: !hasServerUrl));
}

/// Make a `Future` explicitly fire-and-forget without lint complaints.
void unawaited(Future<void> _) {}

class TafaseelApp extends StatelessWidget {
  /// True when there's no saved server URL — first launch flow sends
  /// the user to the settings screen before login.
  final bool needsServerSetup;
  const TafaseelApp({super.key, this.needsServerSetup = false});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'تفاصيل',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.blue.shade700,
          brightness: Brightness.light,
        ),
        useMaterial3: true,
        scaffoldBackgroundColor: Colors.grey.shade50,
        appBarTheme: AppBarTheme(
          backgroundColor: Colors.blue.shade700,
          foregroundColor: Colors.white,
          elevation: 0,
          centerTitle: true,
          titleTextStyle: const TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w600,
            color: Colors.white,
            letterSpacing: 0.3,
          ),
          iconTheme: const IconThemeData(color: Colors.white),
        ),
        cardTheme: CardTheme(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          color: Colors.white,
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        ),
        floatingActionButtonTheme: FloatingActionButtonThemeData(
          backgroundColor: Colors.blue.shade700,
          foregroundColor: Colors.white,
          elevation: 4,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        dividerTheme: DividerThemeData(
          color: Colors.grey.shade200,
          thickness: 1,
          space: 1,
        ),
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          filled: true,
          fillColor: Colors.grey.shade50,
        ),
      ),
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: needsServerSetup
          ? const ServerSettingsScreen(firstRun: true)
          : const _Boot(),
    );
  }
}

/// Decides the first screen: login if no active user yet, else home.
class _Boot extends StatefulWidget {
  const _Boot();

  @override
  State<_Boot> createState() => _BootState();
}

class _BootState extends State<_Boot> {
  Widget? _next;

  @override
  void initState() {
    super.initState();
    _decide();
  }

  Future<void> _decide() async {
    final user = await AuthService.instance.currentUser();
    if (!mounted) return;
    setState(() {
      _next = user == null ? const LoginScreen() : const HomeScreen();
    });
  }

  @override
  Widget build(BuildContext context) {
    final next = _next;
    if (next == null) {
      // Splash — same gradient as login so the boot transition is
      // visually continuous (no white flash).
      return Scaffold(
        body: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: [Colors.blue.shade700, Colors.blue.shade900],
            ),
          ),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 80, height: 80,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.business_center,
                      size: 44, color: Colors.blue.shade700),
                ),
                const SizedBox(height: 16),
                const Text(
                  'تفاصيل',
                  style: TextStyle(
                      fontSize: 26,
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 1.2),
                ),
                const SizedBox(height: 24),
                const SizedBox(
                  width: 28, height: 28,
                  child: CircularProgressIndicator(
                      strokeWidth: 2.5, color: Colors.white),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return next;
  }
}
