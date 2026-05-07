import 'package:flutter/material.dart';

import '../services/auth.dart';
import 'login_screen.dart';

/// Multi-user list. Tap a row to switch active. The plus button adds
/// another employee (LoginScreen with isAddingUser=true). Long-press
/// or trailing icon removes a registered user (revokes server token +
/// deletes local row).
class UserSwitcherScreen extends StatefulWidget {
  const UserSwitcherScreen({super.key});

  @override
  State<UserSwitcherScreen> createState() => _UserSwitcherScreenState();
}

class _UserSwitcherScreenState extends State<UserSwitcherScreen> {
  List<Map<String, Object?>> _users = const [];
  int? _activeUserId;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final users = await AuthService.instance.registeredUsers();
    final active = await AuthService.instance.currentUser();
    if (!mounted) return;
    setState(() {
      _users = users;
      _activeUserId = active?['user_id'] as int?;
    });
  }

  Future<void> _switchTo(int userId) async {
    if (userId == _activeUserId) {
      Navigator.of(context).pop(false);
      return;
    }
    setState(() => _busy = true);
    await AuthService.instance.switchTo(userId);
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  Future<void> _addUser() async {
    final added = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const LoginScreen(isAddingUser: true)),
    );
    if (!mounted) return;
    if (added == true) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _removeUser(Map<String, Object?> u) async {
    final isActive = (u['user_id'] as int) == _activeUserId;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('حذف المستخدم؟'),
        content: Text(
            'حذف ${u['username']} من هذا الجهاز سيُلغي الـ token الحالي. '
            'الفواتير قيد الرفع لهذا المستخدم قد تتأثر.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('إلغاء')),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('حذف')),
        ],
      ),
    );
    if (ok != true) return;
    if (isActive) {
      await AuthService.instance.logoutCurrent();
    } else {
      // Inactive users — quick local removal without server roundtrip.
      await AuthService.instance.switchTo(u['user_id'] as int);
      await AuthService.instance.logoutCurrent();
    }
    if (!mounted) return;
    final remaining = await AuthService.instance.registeredUsers();
    if (!mounted) return;
    if (remaining.isEmpty) {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const LoginScreen()),
        (_) => false,
      );
      return;
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('المستخدمون على هذا الجهاز')),
        body: _busy
            ? const Center(child: CircularProgressIndicator())
            : ListView.separated(
                itemCount: _users.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final u = _users[i];
                  final active = (u['user_id'] as int) == _activeUserId;
                  return ListTile(
                    leading: CircleAvatar(
                      backgroundColor: active ? Colors.green.shade100 : Colors.grey.shade200,
                      child: Text(
                        ((u['display_name'] as String?) ?? u['username'] as String)
                            .characters.first,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    title: Text((u['display_name'] as String?) ?? (u['username'] as String)),
                    subtitle: Text(active ? 'نشط الآن' : 'اضغط للتبديل'),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => _removeUser(u),
                    ),
                    onTap: () => _switchTo(u['user_id'] as int),
                  );
                },
              ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _addUser,
          icon: const Icon(Icons.person_add),
          label: const Text('إضافة مستخدم'),
        ),
      ),
    );
  }
}
