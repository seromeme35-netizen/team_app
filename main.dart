import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:url_launcher/url_launcher.dart';

// ===== models.dart =====

class AppUser {
  final String uid;
  final String name;
  final String phone;
  final String role; // 'admin' | 'player'
  final bool active;

  const AppUser({
    required this.uid,
    required this.name,
    required this.phone,
    required this.role,
    required this.active,
  });

  bool get isAdmin => role == 'admin';

  factory AppUser.fromDoc(DocumentSnapshot<Map<String, dynamic>> d) {
    final m = d.data() ?? <String, dynamic>{};
    return AppUser(
      uid: d.id,
      name: (m['name'] ?? '') as String,
      phone: (m['phone'] ?? '') as String,
      role: (m['role'] ?? 'player') as String,
      active: m['active'] != false,
    );
  }
}

class TeamMatch {
  final String id;
  final String title;
  final String location;
  final String notes;
  final DateTime dateTime;
  final bool cancelled;

  const TeamMatch({
    required this.id,
    required this.title,
    required this.location,
    required this.notes,
    required this.dateTime,
    required this.cancelled,
  });

  factory TeamMatch.fromDoc(DocumentSnapshot<Map<String, dynamic>> d) {
    final m = d.data() ?? <String, dynamic>{};
    return TeamMatch(
      id: d.id,
      title: (m['title'] ?? 'مباراة') as String,
      location: (m['location'] ?? '') as String,
      notes: (m['notes'] ?? '') as String,
      dateTime: (m['dateTime'] as Timestamp?)?.toDate() ?? DateTime.now(),
      cancelled: m['cancelled'] == true,
    );
  }
}

class Reply {
  final String uid;
  final String name;
  final String status; // 'yes' | 'no'
  final String reason;

  const Reply({
    required this.uid,
    required this.name,
    required this.status,
    required this.reason,
  });

  bool get yes => status == 'yes';

  factory Reply.fromDoc(DocumentSnapshot<Map<String, dynamic>> d) {
    final m = d.data() ?? <String, dynamic>{};
    return Reply(
      uid: d.id,
      name: (m['name'] ?? '') as String,
      status: (m['status'] ?? 'no') as String,
      reason: (m['reason'] ?? '') as String,
    );
  }
}

String fmtDate(DateTime d) => DateFormat('EEEE d MMMM yyyy', 'ar').format(d);
String fmtTime(DateTime d) => DateFormat('h:mm a', 'ar').format(d);

// ===== services/app_service.dart =====


class AppException implements Exception {
  final String message;
  AppException(this.message);
  @override
  String toString() => message;
}

/// كل التعامل مع Firebase في مكان واحد.
class AppService {
  AppService._();

  static final FirebaseAuth _auth = FirebaseAuth.instance;
  static final FirebaseFirestore _db = FirebaseFirestore.instance;

  /// يكون true أثناء إنشاء الحساب حتى لا تُستبدل شاشة الدخول قبل انتهاء العملية.
  static final ValueNotifier<bool> registering = ValueNotifier<bool>(false);

  // ---------------------------------------------------------------- الهوية

  /// يحوّل الأرقام العربية إلى إنجليزية ويحذف أي رمز غير رقمي.
  static String normalizePhone(String input) {
    const ar = '٠١٢٣٤٥٦٧٨٩';
    final b = StringBuffer();
    for (final r in input.runes) {
      final ch = String.fromCharCode(r);
      final i = ar.indexOf(ch);
      if (i >= 0) {
        b.write(i);
      } else if (RegExp(r'[0-9]').hasMatch(ch)) {
        b.write(ch);
      }
    }
    return b.toString();
  }

  // الدخول يعتمد على حساب Email/Password مشتق من الهاتف والرمز.
  static String _email(String phone) => '$phone@fcteam.app';
  static String _password(String code, String phone) => '${code.trim()}_$phone';

  static Future<void> signIn({required String phone, required String code}) async {
    final p = normalizePhone(phone);
    await _auth.signInWithEmailAndPassword(
      email: _email(p),
      password: _password(code, p),
    );
  }

  static Future<void> register({
    required String name,
    required String phone,
    required String code,
    required bool asAdmin,
  }) async {
    final p = normalizePhone(phone);
    final c = code.trim();
    registering.value = true;
    try {
      UserCredential cred;
      try {
        cred = await _auth
            .createUserWithEmailAndPassword(
              email: _email(p),
              password: _password(c, p),
            )
            .timeout(const Duration(seconds: 25));
      } on TimeoutException {
        throw AppException('الخطوة 1 (إنشاء الحساب) تأخرت ولم ترد. تحقق من الإنترنت');
      } on FirebaseAuthException catch (e) {
        if (e.code == 'email-already-in-use') {
          throw AppException('هذا الرقم مسجّل مسبقاً، استخدم تسجيل الدخول');
        }
        throw AppException('الخطوة 1 فشلت [${e.code}] ${e.message ?? ''}');
      }
      final user = cred.user!;
      final batch = _db.batch();
      batch.set(_db.doc('joins/${user.uid}'), {'code': c});
      batch.set(_db.doc('users/${user.uid}'), {
        'name': name.trim(),
        'phone': p,
        'role': asAdmin ? 'admin' : 'player',
        'createdAt': FieldValue.serverTimestamp(),
      });
      try {
        await batch.commit().timeout(const Duration(seconds: 25));
      } on TimeoutException {
        await user.delete().catchError((_) {});
        throw AppException('الخطوة 2 (حفظ البيانات) تأخرت ولم ترد. قد تكون قاعدة البيانات غير متاحة');
      } on FirebaseException catch (e) {
        await user.delete().catchError((_) {});
        if (e.code == 'permission-denied') {
          throw AppException(
              (asAdmin ? 'رمز المدراء غير صحيح' : 'رمز الفريق غير صحيح') +
                  ' [permission-denied]');
        }
        throw AppException('الخطوة 2 فشلت [${e.code}] ${e.message ?? ''}');
      }
    } finally {
      registering.value = false;
    }
  }

  static Future<void> signOut() => _auth.signOut();

  // ---------------------------------------------------------------- القراءة

  static Stream<DocumentSnapshot<Map<String, dynamic>>> userDoc(String uid) =>
      _db.doc('users/$uid').snapshots();

  static Stream<List<AppUser>> playersStream() => _db
      .collection('users')
      .snapshots()
      .map((s) => s.docs.map(AppUser.fromDoc).toList()
        ..sort((a, b) => a.name.compareTo(b.name)));

  static Stream<List<TeamMatch>> matchesStream() => _db
      .collection('matches')
      .orderBy('dateTime')
      .snapshots()
      .map((s) => s.docs.map(TeamMatch.fromDoc).toList());

  static Stream<TeamMatch?> matchStream(String id) => _db
      .doc('matches/$id')
      .snapshots()
      .map((d) => d.exists ? TeamMatch.fromDoc(d) : null);

  static Stream<List<Reply>> repliesStream(String matchId) => _db
      .collection('matches/$matchId/responses')
      .snapshots()
      .map((s) => s.docs.map(Reply.fromDoc).toList());

  static Stream<Reply?> myReplyStream(String matchId, String uid) => _db
      .doc('matches/$matchId/responses/$uid')
      .snapshots()
      .map((d) => d.exists ? Reply.fromDoc(d) : null);

  // ---------------------------------------------------------------- الكتابة

  static Future<void> setReply(
      String matchId, AppUser user, String status, String reason) {
    return _db.doc('matches/$matchId/responses/${user.uid}').set({
      'status': status,
      'reason': reason.trim(),
      'name': user.name,
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }

  static Future<void> saveMatch({
    String? id,
    required String title,
    required DateTime dateTime,
    required String location,
    required String notes,
  }) {
    final data = <String, dynamic>{
      'title': title.trim(),
      'dateTime': Timestamp.fromDate(dateTime),
      'location': location.trim(),
      'notes': notes.trim(),
      'updatedAt': FieldValue.serverTimestamp(),
    };
    if (id == null) {
      data['cancelled'] = false;
      data['createdBy'] = _auth.currentUser?.uid;
      return _db.collection('matches').add(data).then((_) {});
    }
    return _db.doc('matches/$id').update(data);
  }

  static Future<void> setCancelled(String id, bool cancelled) =>
      _db.doc('matches/$id').update({'cancelled': cancelled});

  static Future<void> deleteMatch(String id) async {
    final replies = await _db.collection('matches/$id/responses').get();
    final batch = _db.batch();
    for (final d in replies.docs) {
      batch.delete(d.reference);
    }
    batch.delete(_db.doc('matches/$id'));
    await batch.commit();
  }

  static Future<void> setPlayerActive(String uid, bool active) =>
      _db.doc('users/$uid').update({'active': active});
}

// ===== screens/login_screen.dart =====


class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _code = TextEditingController();

  bool _register = false;
  bool _asAdmin = false;
  bool _busy = false;
  bool _hide = true;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_register) {
        await AppService.register(
          name: _name.text,
          phone: _phone.text,
          code: _code.text,
          asAdmin: _asAdmin,
        );
      } else {
        await AppService.signIn(phone: _phone.text, code: _code.text)
            .timeout(const Duration(seconds: 25));
      }
    } on AppException catch (e) {
      _error = e.message;
    } on FirebaseAuthException catch (e) {
      _error = '${_authMessage(e.code)}\n[${e.code}] ${e.message ?? ''}';
    } catch (e) {
      _error = 'خطأ غير متوقع: $e';
    }
    if (mounted) setState(() => _busy = false);
  }

  String _authMessage(String code) {
    switch (code) {
      case 'invalid-credential':
      case 'wrong-password':
      case 'user-not-found':
      case 'invalid-login-credentials':
        return 'الرقم أو الرمز غير صحيح، أو لم تسجّل بعد';
      case 'email-already-in-use':
        return 'هذا الرقم مسجّل مسبقاً، استخدم تسجيل الدخول';
      case 'network-request-failed':
        return 'تحقق من اتصالك بالإنترنت';
      case 'weak-password':
        return 'الرمز قصير جداً';
      case 'operation-not-allowed':
        return 'لم يُفعَّل تسجيل Email/Password في Firebase';
      case 'too-many-requests':
        return 'محاولات كثيرة، انتظر قليلاً ثم أعد المحاولة';
      default:
        return 'تعذّر إتمام العملية ($code)';
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Form(
                key: _form,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(Icons.sports_soccer, size: 72, color: scheme.primary),
                    const SizedBox(height: 8),
                    Text(
                      'فريق الكرة',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _register ? 'إنشاء حساب جديد' : 'تسجيل الدخول',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 24),
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment<bool>(value: false, label: Text('دخول')),
                        ButtonSegment<bool>(value: true, label: Text('حساب جديد')),
                      ],
                      selected: {_register},
                      onSelectionChanged: _busy
                          ? null
                          : (s) => setState(() {
                                _register = s.first;
                                _error = null;
                              }),
                    ),
                    const SizedBox(height: 16),
                    if (_register) ...[
                      TextFormField(
                        controller: _name,
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(
                          labelText: 'الاسم',
                          prefixIcon: Icon(Icons.person),
                        ),
                        validator: (v) => (v == null || v.trim().isEmpty)
                            ? 'أدخل اسمك'
                            : null,
                      ),
                      const SizedBox(height: 12),
                    ],
                    TextFormField(
                      controller: _phone,
                      keyboardType: TextInputType.phone,
                      textInputAction: TextInputAction.next,
                      textDirection: TextDirection.ltr,
                      decoration: const InputDecoration(
                        labelText: 'رقم الهاتف',
                        prefixIcon: Icon(Icons.phone),
                      ),
                      validator: (v) =>
                          AppService.normalizePhone(v ?? '').length < 8
                              ? 'أدخل رقم هاتف صحيح'
                              : null,
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      controller: _code,
                      obscureText: _hide,
                      textInputAction: TextInputAction.done,
                      onFieldSubmitted: (_) => _busy ? null : _submit(),
                      decoration: InputDecoration(
                        labelText: _register && _asAdmin
                            ? 'رمز المدراء'
                            : 'رمز الفريق',
                        prefixIcon: const Icon(Icons.key),
                        suffixIcon: IconButton(
                          icon: Icon(
                              _hide ? Icons.visibility : Icons.visibility_off),
                          onPressed: () => setState(() => _hide = !_hide),
                        ),
                      ),
                      validator: (v) => (v == null || v.trim().length < 4)
                          ? 'أدخل الرمز'
                          : null,
                    ),
                    if (_register)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('أنا مدير الفريق'),
                        subtitle: const Text('استخدم رمز المدراء بدل رمز الفريق'),
                        value: _asAdmin,
                        onChanged: (v) => setState(() => _asAdmin = v),
                      ),
                    if (_error != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: scheme.error),
                      ),
                    ],
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _busy ? null : _submit,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: _busy
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Text(_register ? 'إنشاء الحساب' : 'دخول'),
                      ),
                    ),
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() {
                                _register = !_register;
                                _error = null;
                              }),
                      child: Text(_register
                          ? 'لديّ حساب، تسجيل الدخول'
                          : 'لاعب جديد؟ أنشئ حساباً'),
                    ),
                    const SizedBox(height: 8),
                    const Text('الإصدار 3',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 11, color: Colors.grey)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ===== screens/home_screen.dart =====


class HomeScreen extends StatelessWidget {
  final AppUser user;
  const HomeScreen({super.key, required this.user});

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('مباريات الفريق'),
              Text(
                '${user.name}${user.isAdmin ? ' • مدير' : ''}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            if (user.isAdmin)
              IconButton(
                tooltip: 'اللاعبون',
                icon: const Icon(Icons.groups),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (_) => PlayersScreen(currentUser: user)),
                ),
              ),
            IconButton(
              tooltip: 'تسجيل الخروج',
              icon: const Icon(Icons.logout),
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('تسجيل الخروج؟'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('إلغاء')),
                      FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('خروج')),
                    ],
                  ),
                );
                if (ok == true) await AppService.signOut();
              },
            ),
          ],
          bottom: const TabBar(
            tabs: [Tab(text: 'القادمة'), Tab(text: 'السابقة')],
          ),
        ),
        floatingActionButton: user.isAdmin
            ? FloatingActionButton.extended(
                icon: const Icon(Icons.add),
                label: const Text('مباراة جديدة'),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const MatchFormScreen()),
                ),
              )
            : null,
        body: StreamBuilder<List<TeamMatch>>(
          stream: AppService.matchesStream(),
          builder: (context, snap) {
            if (snap.hasError) {
              return const Center(child: Text('تعذّر تحميل المباريات'));
            }
            if (!snap.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final cutoff = DateTime.now().subtract(const Duration(hours: 3));
            final all = snap.data!;
            final upcoming =
                all.where((m) => m.dateTime.isAfter(cutoff)).toList();
            final past = all.where((m) => !m.dateTime.isAfter(cutoff)).toList()
              ..sort((a, b) => b.dateTime.compareTo(a.dateTime));
            return TabBarView(
              children: [
                _MatchList(
                    matches: upcoming,
                    user: user,
                    empty: user.isAdmin
                        ? 'لا توجد مباريات قادمة. أضف مباراة من الزر بالأسفل.'
                        : 'لا توجد مباريات قادمة حالياً.'),
                _MatchList(
                    matches: past, user: user, empty: 'لا توجد مباريات سابقة.'),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _MatchList extends StatelessWidget {
  final List<TeamMatch> matches;
  final AppUser user;
  final String empty;
  const _MatchList(
      {required this.matches, required this.user, required this.empty});

  @override
  Widget build(BuildContext context) {
    if (matches.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(empty, textAlign: TextAlign.center),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
      itemCount: matches.length,
      itemBuilder: (context, i) {
        final m = matches[i];
        return Card(
          child: ListTile(
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) =>
                      MatchDetailScreen(matchId: m.id, user: user)),
            ),
            title: Text(
              m.title,
              style: TextStyle(
                fontWeight: FontWeight.bold,
                decoration: m.cancelled ? TextDecoration.lineThrough : null,
              ),
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '${fmtDate(m.dateTime)}\n${fmtTime(m.dateTime)}'
                '${m.location.isEmpty ? '' : ' • ${m.location}'}',
              ),
            ),
            isThreeLine: true,
            trailing: m.cancelled
                ? const Chip(label: Text('ملغاة'))
                : _MyStatus(matchId: m.id, uid: user.uid),
          ),
        );
      },
    );
  }
}

class _MyStatus extends StatelessWidget {
  final String matchId;
  final String uid;
  const _MyStatus({required this.matchId, required this.uid});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Reply?>(
      stream: AppService.myReplyStream(matchId, uid),
      builder: (context, snap) {
        final r = snap.data;
        if (r == null) {
          return const Chip(
            avatar: Icon(Icons.help_outline, size: 18),
            label: Text('لم تردّ'),
          );
        }
        return Chip(
          avatar: Icon(
            r.yes ? Icons.check_circle : Icons.cancel,
            size: 18,
            color: r.yes ? Colors.green : Colors.red,
          ),
          label: Text(r.yes ? 'سأحضر' : 'معتذر'),
        );
      },
    );
  }
}

// ===== screens/match_form_screen.dart =====


/// إضافة مباراة جديدة أو تعديل مباراة موجودة (للمدراء فقط).
class MatchFormScreen extends StatefulWidget {
  final TeamMatch? match;
  const MatchFormScreen({super.key, this.match});

  @override
  State<MatchFormScreen> createState() => _MatchFormScreenState();
}

class _MatchFormScreenState extends State<MatchFormScreen> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _title;
  late final TextEditingController _location;
  late final TextEditingController _notes;
  late DateTime _date;
  late TimeOfDay _time;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final m = widget.match;
    final fallback = DateTime.now().add(const Duration(days: 1));
    final dt = m?.dateTime ?? DateTime(fallback.year, fallback.month, fallback.day, 18);
    _title = TextEditingController(text: m?.title ?? 'مباراة');
    _location = TextEditingController(text: m?.location ?? '');
    _notes = TextEditingController(text: m?.notes ?? '');
    _date = DateTime(dt.year, dt.month, dt.day);
    _time = TimeOfDay.fromDateTime(dt);
  }

  @override
  void dispose() {
    _title.dispose();
    _location.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final first = _date.isBefore(now) ? _date : now;
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: first.subtract(const Duration(days: 365)),
      lastDate: now.add(const Duration(days: 730)),
    );
    if (picked != null) setState(() => _date = picked);
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(context: context, initialTime: _time);
    if (picked != null) setState(() => _time = picked);
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    setState(() => _busy = true);
    try {
      await AppService.saveMatch(
        id: widget.match?.id,
        title: _title.text,
        dateTime: DateTime(
            _date.year, _date.month, _date.day, _time.hour, _time.minute),
        location: _location.text,
        notes: _notes.text,
      );
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذّر حفظ المباراة، حاول مرة أخرى')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.match != null;
    final shown = DateTime(
        _date.year, _date.month, _date.day, _time.hour, _time.minute);
    return Scaffold(
      appBar: AppBar(title: Text(editing ? 'تعديل المباراة' : 'مباراة جديدة')),
      body: Form(
        key: _form,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextFormField(
              controller: _title,
              decoration: const InputDecoration(
                labelText: 'عنوان المباراة',
                hintText: 'مثال: مباراة ودية ضد فريق ...',
                prefixIcon: Icon(Icons.sports_soccer),
              ),
              validator: (v) =>
                  (v == null || v.trim().isEmpty) ? 'أدخل عنواناً' : null,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.calendar_today),
                    label: Text(fmtDate(shown), textAlign: TextAlign.center),
                    onPressed: _pickDate,
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  icon: const Icon(Icons.access_time),
                  label: Text(fmtTime(shown)),
                  onPressed: _pickTime,
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _location,
              decoration: const InputDecoration(
                labelText: 'الملعب / المكان',
                prefixIcon: Icon(Icons.place),
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _notes,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(
                labelText: 'ملاحظات (اختياري)',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: _busy ? null : _save,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: _busy
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(editing ? 'حفظ التعديلات' : 'نشر المباراة'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ===== screens/match_detail_screen.dart =====


class MatchDetailScreen extends StatelessWidget {
  final String matchId;
  final AppUser user;
  const MatchDetailScreen(
      {super.key, required this.matchId, required this.user});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<TeamMatch?>(
      stream: AppService.matchStream(matchId),
      builder: (context, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return Scaffold(
            appBar: AppBar(),
            body: const Center(child: CircularProgressIndicator()),
          );
        }
        final m = snap.data;
        if (m == null) {
          return Scaffold(
            appBar: AppBar(),
            body: const Center(child: Text('هذه المباراة لم تعد موجودة')),
          );
        }
        return Scaffold(
          appBar: AppBar(
            title: Text(m.title),
            actions: [
              if (user.isAdmin)
                PopupMenuButton<String>(
                  onSelected: (v) => _onMenu(context, v, m),
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'edit', child: Text('تعديل')),
                    PopupMenuItem(
                      value: 'cancel',
                      child: Text(m.cancelled ? 'إعادة تفعيل المباراة' : 'إلغاء المباراة'),
                    ),
                    const PopupMenuItem(value: 'delete', child: Text('حذف')),
                  ],
                ),
            ],
          ),
          body: _DetailBody(match: m, user: user),
        );
      },
    );
  }

  Future<void> _onMenu(BuildContext context, String action, TeamMatch m) async {
    switch (action) {
      case 'edit':
        Navigator.push(context,
            MaterialPageRoute(builder: (_) => MatchFormScreen(match: m)));
        break;
      case 'cancel':
        await AppService.setCancelled(m.id, !m.cancelled);
        break;
      case 'delete':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('حذف المباراة؟'),
            content: const Text('سيُحذف معها كل الردود (حضور واعتذار).'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('إلغاء')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('حذف')),
            ],
          ),
        );
        if (ok == true) {
          await AppService.deleteMatch(m.id);
          if (context.mounted) Navigator.pop(context);
        }
        break;
    }
  }
}

class _DetailBody extends StatelessWidget {
  final TeamMatch match;
  final AppUser user;
  const _DetailBody({required this.match, required this.user});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<Reply>>(
      stream: AppService.repliesStream(match.id),
      builder: (context, rs) {
        return StreamBuilder<List<AppUser>>(
          stream: AppService.playersStream(),
          builder: (context, ps) {
            if (rs.hasError || ps.hasError) {
              return const Center(child: Text('تعذّر تحميل البيانات'));
            }
            if (!rs.hasData || !ps.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final replies = rs.data!;
            final players = ps.data!.where((p) => p.active).toList();

            int byName(Reply a, Reply b) => a.name.compareTo(b.name);
            final yes = replies.where((r) => r.yes).toList()..sort(byName);
            final no = replies.where((r) => !r.yes).toList()..sort(byName);
            final answered = replies.map((r) => r.uid).toSet();
            final waiting =
                players.where((p) => !answered.contains(p.uid)).toList();

            Reply? mine;
            for (final r in replies) {
              if (r.uid == user.uid) mine = r;
            }

            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _InfoCard(match: match),
                const SizedBox(height: 16),
                if (!match.cancelled) ...[
                  Text('ردّك', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _ChoiceButton(
                          label: 'سأحضر',
                          icon: Icons.check_circle,
                          color: Colors.green,
                          selected: mine != null && mine.yes,
                          onTap: () =>
                              AppService.setReply(match.id, user, 'yes', ''),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _ChoiceButton(
                          label: 'أعتذر',
                          icon: Icons.cancel,
                          color: Colors.red,
                          selected: mine != null && !mine.yes,
                          onTap: () async {
                            final reason = await _askReason(context);
                            if (reason != null) {
                              await AppService.setReply(
                                  match.id, user, 'no', reason);
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                ],
                _CountsRow(
                    yes: yes.length, no: no.length, waiting: waiting.length),
                const SizedBox(height: 12),
                _Section(
                  title: 'سيحضرون',
                  color: Colors.green,
                  icon: Icons.check_circle,
                  count: yes.length,
                  children: [
                    for (final r in yes) ListTile(dense: true, title: Text(r.name)),
                  ],
                ),
                _Section(
                  title: 'معتذرون',
                  color: Colors.red,
                  icon: Icons.cancel,
                  count: no.length,
                  children: [
                    for (final r in no)
                      ListTile(
                        dense: true,
                        title: Text(r.name),
                        subtitle: r.reason.isEmpty ? null : Text(r.reason),
                      ),
                  ],
                ),
                _Section(
                  title: 'لم يردّوا بعد',
                  color: Colors.orange,
                  icon: Icons.hourglass_empty,
                  count: waiting.length,
                  children: [
                    for (final p in waiting)
                      ListTile(
                        dense: true,
                        title: Text(p.name),
                        trailing: user.isAdmin
                            ? IconButton(
                                tooltip: 'اتصال',
                                icon: const Icon(Icons.call),
                                onPressed: () => launchUrl(
                                    Uri(scheme: 'tel', path: p.phone)),
                              )
                            : null,
                      ),
                  ],
                ),
                if (user.isAdmin) ...[
                  const SizedBox(height: 16),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.copy),
                    label: const Text('نسخ ملخص الحضور (للمجموعة)'),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(
                          text: _summary(match, yes, no, waiting)));
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('تم نسخ الملخص')),
                        );
                      }
                    },
                  ),
                ],
              ],
            );
          },
        );
      },
    );
  }

  String _summary(
      TeamMatch m, List<Reply> yes, List<Reply> no, List<AppUser> waiting) {
    final b = StringBuffer()
      ..writeln('⚽ ${m.title}')
      ..writeln('📅 ${fmtDate(m.dateTime)} - ${fmtTime(m.dateTime)}');
    if (m.location.isNotEmpty) b.writeln('📍 ${m.location}');
    b
      ..writeln()
      ..writeln('✅ سيحضرون (${yes.length}):')
      ..writeln(yes.isEmpty ? '-' : yes.map((r) => '• ${r.name}').join('\n'))
      ..writeln()
      ..writeln('❌ معتذرون (${no.length}):')
      ..writeln(no.isEmpty
          ? '-'
          : no
              .map((r) => '• ${r.name}${r.reason.isEmpty ? '' : ' (${r.reason})'}')
              .join('\n'))
      ..writeln()
      ..writeln('⏳ لم يردّوا (${waiting.length}):')
      ..write(waiting.isEmpty ? '-' : waiting.map((p) => '• ${p.name}').join('\n'));
    return b.toString();
  }

  Future<String?> _askReason(BuildContext context) {
    final c = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('سبب الاعتذار'),
        content: TextField(
          controller: c,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'اختياري'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, c.text),
              child: const Text('تأكيد')),
        ],
      ),
    );
  }
}

class _InfoCard extends StatelessWidget {
  final TeamMatch match;
  const _InfoCard({required this.match});

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (match.cancelled)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text('هذه المباراة ملغاة',
                    textAlign: TextAlign.center),
              ),
            _row(Icons.calendar_today, fmtDate(match.dateTime)),
            _row(Icons.access_time, fmtTime(match.dateTime)),
            if (match.location.isNotEmpty) _row(Icons.place, match.location),
            if (match.notes.isNotEmpty) _row(Icons.notes, match.notes),
          ],
        ),
      ),
    );
  }

  Widget _row(IconData icon, String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 20),
            const SizedBox(width: 12),
            Expanded(child: Text(text)),
          ],
        ),
      );
}

class _ChoiceButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color color;
  final bool selected;
  final VoidCallback onTap;
  const _ChoiceButton({
    required this.label,
    required this.icon,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final pad = const EdgeInsets.symmetric(vertical: 14);
    if (selected) {
      return FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: color, padding: pad),
        icon: Icon(icon),
        label: Text(label),
        onPressed: onTap,
      );
    }
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(foregroundColor: color, padding: pad),
      icon: Icon(icon),
      label: Text(label),
      onPressed: onTap,
    );
  }
}

class _CountsRow extends StatelessWidget {
  final int yes, no, waiting;
  const _CountsRow(
      {required this.yes, required this.no, required this.waiting});

  @override
  Widget build(BuildContext context) {
    Widget cell(String label, int n, Color c) => Expanded(
          child: Column(
            children: [
              Text('$n',
                  style: Theme.of(context)
                      .textTheme
                      .headlineSmall
                      ?.copyWith(color: c, fontWeight: FontWeight.bold)),
              Text(label, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        );
    return Row(
      children: [
        cell('سيحضرون', yes, Colors.green),
        cell('معتذرون', no, Colors.red),
        cell('لم يردّوا', waiting, Colors.orange),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  final String title;
  final Color color;
  final IconData icon;
  final int count;
  final List<Widget> children;
  const _Section({
    required this.title,
    required this.color,
    required this.icon,
    required this.count,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ExpansionTile(
        initiallyExpanded: true,
        leading: Icon(icon, color: color),
        title: Text('$title ($count)'),
        children: children.isEmpty
            ? const [
                Padding(
                  padding: EdgeInsets.only(bottom: 12),
                  child: Text('لا أحد'),
                ),
              ]
            : children,
      ),
    );
  }
}

// ===== screens/players_screen.dart =====


/// قائمة اللاعبين والمدراء (للمدراء فقط).
class PlayersScreen extends StatelessWidget {
  final AppUser currentUser;
  const PlayersScreen({super.key, required this.currentUser});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('اللاعبون')),
      body: StreamBuilder<List<AppUser>>(
        stream: AppService.playersStream(),
        builder: (context, snap) {
          if (snap.hasError) {
            return const Center(child: Text('تعذّر تحميل اللاعبين'));
          }
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final list = snap.data!;
          if (list.isEmpty) {
            return const Center(child: Text('لا يوجد لاعبون بعد'));
          }
          return ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final p = list[i];
              final isMe = p.uid == currentUser.uid;
              return ListTile(
                enabled: p.active,
                leading: CircleAvatar(
                  child: Text(p.name.isEmpty ? '?' : p.name.characters.first),
                ),
                title: Text(p.name + (isMe ? ' (أنت)' : '')),
                subtitle: Text(
                  '${p.phone}${p.isAdmin ? ' • مدير' : ''}${p.active ? '' : ' • موقوف'}',
                  textDirection: TextDirection.rtl,
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'اتصال',
                      icon: const Icon(Icons.call),
                      onPressed: () =>
                          launchUrl(Uri(scheme: 'tel', path: p.phone)),
                    ),
                    if (!isMe && !p.isAdmin)
                      PopupMenuButton<String>(
                        onSelected: (_) =>
                            AppService.setPlayerActive(p.uid, !p.active),
                        itemBuilder: (_) => [
                          PopupMenuItem(
                            value: 'toggle',
                            child: Text(p.active
                                ? 'إيقاف اللاعب'
                                : 'إعادة تفعيل اللاعب'),
                          ),
                        ],
                      ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

// ===== firebase_options.dart =====
// ضع هنا قيم تطبيق الويب من Firebase:
// Project settings ← General ← Your apps ← (Web app) ← SDK setup and configuration
// هذه القيم ليست سرّية؛ الحماية تأتي من قواعد Firestore.

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform => const FirebaseOptions(
        apiKey: 'AIzaSyAU2iT-tlpg3V-N5Y1-P6m23QJB7cqXFKE',
        appId: '1:656936173758:web:a675c0e55b662b41fadeef',
        messagingSenderId: '656936173758',
        projectId: 'myteam-4dc30',
        authDomain: 'myteam-4dc30.firebaseapp.com',
        storageBucket: 'myteam-4dc30.firebasestorage.app',
      );
}

// ===== main.dart =====


Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  await initializeDateFormatting('ar');
  runApp(const TeamApp());
}

class TeamApp extends StatelessWidget {
  const TeamApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'فريق الكرة',
      debugShowCheckedModeBanner: false,
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF1B8A4B),
        inputDecorationTheme: const InputDecorationTheme(
          border: OutlineInputBorder(),
        ),
      ),
      home: const AuthGate(),
    );
  }
}

/// يقرّر أي شاشة تظهر: الدخول، أو الرئيسية، أو انتظار تفعيل الحساب.
class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: AppService.registering,
      builder: (context, registering, _) {
        return StreamBuilder<User?>(
          stream: FirebaseAuth.instance.authStateChanges(),
          builder: (context, snap) {
            if (snap.connectionState == ConnectionState.waiting) {
              return const _Splash();
            }
            final user = snap.data;
            if (registering || user == null) {
              return const LoginScreen(key: ValueKey('login'));
            }
            return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              stream: AppService.userDoc(user.uid),
              builder: (context, ps) {
                if (ps.connectionState == ConnectionState.waiting) {
                  return const _Splash();
                }
                final doc = ps.data;
                if (ps.hasError || doc == null || !doc.exists) {
                  return const _Blocked(
                      'جارٍ تجهيز حسابك... إن استمرت هذه الشاشة فتواصل مع مدير الفريق.');
                }
                final me = AppUser.fromDoc(doc);
                if (!me.active) {
                  return const _Blocked('تم إيقاف حسابك. تواصل مع مدير الفريق.');
                }
                return HomeScreen(user: me);
              },
            );
          },
        );
      },
    );
  }
}

class _Splash extends StatelessWidget {
  const _Splash();
  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: CircularProgressIndicator()));
}

class _Blocked extends StatelessWidget {
  final String message;
  const _Blocked(this.message);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.sports_soccer, size: 56),
              const SizedBox(height: 16),
              Text(message, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              OutlinedButton(
                onPressed: AppService.signOut,
                child: const Text('تسجيل الخروج'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

