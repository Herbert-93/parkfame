import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'api_service.dart';
import 'models.dart';
import 'offline.dart';
import 'utils.dart';

/// What happened when a car was checked out.
/// A "day" is an 18-hour window that starts when a vehicle is logged in (it does not follow midnight).
const Duration dayLength = Duration(hours: 18);

class PayOutcome {
  final num amount;
  final bool sent; // false = saved on the phone, will be sent when the connection is back
  PayOutcome(this.amount, this.sent);
}

class CheckoutOutcome {
  final Quote quote;
  final bool sent; // false = saved on the phone, will be sent when the connection is back
  CheckoutOutcome(this.quote, this.sent);
}

class AppState extends ChangeNotifier {
  final api = ApiService();
  Map<String, dynamic>? me;
  Lot? lot;
  List<Lot> allLots = []; // every lot this account may work in (admins can have several)

  List<ParkSession> _serverParked = [];
  List<ParkSession> _serverHistory = [];
  List<ParkSession> _serverUnpaid = []; // vehicles that already left but still owe money (all of them, not just the latest)
  List<PendingOp> pending = []; // saved on this phone, waiting to be sent
  Map<String, String> rejectedMsgs = {}; // things the server refused when they were finally sent
  Map<String, DateTime?> _monthly = {}; // monthly payers of this lot: plate -> paid until (null = no end date)

  // The lists below are worked out once per change instead of on every screen rebuild (keeps the app quick).
  List<ParkSession>? _parkedCache;
  List<ParkSession>? _historyCache;
  List<ParkSession>? _notPaidCache;
  List<ParkSession>? _parkedScreenCache;
  Map<String, int>? _timesCache; // plate -> how many of its records are still not paid
  Map<String, num>? _owedCache; // plate -> total it still owes

  @override
  void notifyListeners() {
    _parkedCache = null;
    _historyCache = null;
    _notPaidCache = null;
    _parkedScreenCache = null;
    _timesCache = null;
    _owedCache = null;
    super.notifyListeners();
  }

  bool offline = false; // true when the last attempt to reach the server failed
  bool syncing = false;
  bool loading = false;
  String? error;
  Timer? _timer;
  bool _refreshing = false;

  String get name => (me?['name'] ?? '') as String;
  String get email => (me?['email'] ?? '') as String;
  String get role => (me?['role'] ?? '') as String;
  bool get isAdmin => role == 'admin'; // admin accounts can also work as attendants, and are the only ones who can back-date
  int get pendingCount => pending.length;
  List<String> get rejected => rejectedMsgs.values.toList();

  String get _uid => FirebaseAuth.instance.currentUser?.uid ?? 'anon';
  String _k(String n) => '${_uid}_$n';
  String _photoName(PendingOp o) => _k('photo_${o.id}.jpg');

  // ---- what the screens show: server data + things still waiting on this phone -------------------------------
  /// Start of the latest 18-hour day among the records received from the server.
  DateTime? _latestServerDay() {
    DateTime? best;
    for (final s in [..._serverParked, ..._serverHistory, ..._serverUnpaid]) {
      final d = s.dayStart ?? s.entryAt;
      if (best == null || d.isAfter(best)) best = d;
    }
    return best;
  }

  /// Check-ins saved on this phone that are waiting for a connection. They get their day with the same rule as the
  /// server (the first vehicle after a day has ended starts a new day); the server confirms it when it receives them.
  List<ParkSession> get _localCheckIns {
    final out = <ParkSession>[];
    var cur = _latestServerDay();
    for (final o in pending) {
      if (o.type != 'checkin' || lot == null || o.data['lotId'] != lot!.id || _serverParked.any((s) => s.id == o.sessionId)) continue;
      final entry = DateTime.parse((o.data['entryAt'] ?? o.data['capturedAt']) as String).toLocal();
      if (cur == null || !entry.isBefore(cur.add(dayLength))) cur = entry;
      out.add(_localSession(o, cur ?? entry));
    }
    return out;
  }

  List<ParkSession> get parked {
    final cached = _parkedCache;
    if (cached != null) return cached;
    final leaving = {for (final o in pending) if (o.type == 'checkout') o.data['sessionId'] as String};
    return _parkedCache = [..._localCheckIns, ..._serverParked].where((s) => !leaving.contains(s.id)).map(_overlay).toList();
  }

  /// The record with any payments that are still waiting to be sent added in, so the screens show them at once.
  ParkSession _overlay(ParkSession s) {
    var out = s;
    for (final o in pending) {
      if (o.type == 'pay' && o.data['sessionId'] == s.id) {
        out = out.withPayment(Payment(o.data['amount'] as num, DateTime.parse(o.data['at'] as String).toLocal()));
      }
    }
    return out;
  }

  /// What the vehicle costs: the final fee once it left, the live fee while it is still parked.
  num feeOf(ParkSession s) => s.status == 'exited' ? (s.amount ?? 0) : _quoteAt(s, DateTime.now()).amount;

  /// What the vehicle still owes (0 = paid in full).
  num balanceOf(ParkSession s) {
    final b = feeOf(s) - s.paidAmount;
    return b > 0 ? b : 0;
  }

  /// What is due when the vehicle checks in (first block / first night / flat day fee).
  num firstFee(String size, String parkingType, String plate) {
    final t = DateTime.now();
    return stayQuote(t, t.add(const Duration(minutes: 1)), size, lot!.rates, parkingType: parkingType, monthly: isMonthlyPlate(plate)).amount;
  }

  /// Everything that has not been paid in full: vehicles still parked AND vehicles that already left, oldest first.
  List<ParkSession> get notPaid {
    final cached = _notPaidCache;
    if (cached != null) return cached;
    final seen = <String>{};
    final out = <ParkSession>[];
    for (final s in [...parked, ...history, ..._serverUnpaid.map(_overlay)]) {
      if (seen.add(s.id) && balanceOf(s) > 0) out.add(s);
    }
    out.sort((a, b) => a.entryAt.compareTo(b.entryAt));
    return _notPaidCache = out;
  }

  int get notPaidCount => notPaid.length;

  void _buildPlateStats() {
    final t = <String, int>{};
    final o = <String, num>{};
    for (final s in notPaid) {
      final p = normPlate(s.plate);
      t[p] = (t[p] ?? 0) + 1;
      o[p] = (o[p] ?? 0) + balanceOf(s);
    }
    _timesCache = t;
    _owedCache = o;
  }

  /// How many times this vehicle (plate) has not paid: the number of its records that are still not paid in full.
  int timesNotPaid(String plate) {
    if (_timesCache == null) _buildPlateStats();
    return _timesCache![normPlate(plate)] ?? 0;
  }

  /// Everything this vehicle (plate) still owes, over all its unpaid records.
  num owedByPlate(String plate) {
    if (_owedCache == null) _buildPlateStats();
    return _owedCache![normPlate(plate)] ?? 0;
  }

  /// What the Parked screen shows. Once a day (18 hours) is over, vehicles of that day that still owe money are only
  /// shown on the Not Paid screen, which leaves the Parked screen free for the new day. Vehicles that are up to date
  /// with their payments stay listed for as long as they are parked.
  List<ParkSession> get parkedScreen {
    final cached = _parkedScreenCache;
    if (cached != null) return cached;
    final day = currentDayStart;
    final running = day != null && DateTime.now().isBefore(day.add(dayLength));
    return _parkedScreenCache = parked.where((s) {
      if (balanceOf(s) <= 0) return true;
      return running && (s.dayStart ?? s.entryAt).isAtSameMomentAs(day!);
    }).toList();
  }

  /// Unpaid vehicles taken off the Parked screen because their day is over (they are on the Not Paid screen).
  int get movedToNotPaidCount => parked.length - parkedScreen.length;

  bool isMonthlyPlate(String plate) {
    final p = normPlate(plate);
    if (!_monthly.containsKey(p)) return false;
    final until = _monthly[p];
    return until == null || until.isAfter(DateTime.now());
  }

  Map<String, DateTime?> _parseMonthly(List<dynamic> raw) {
    final m = <String, DateTime?>{};
    for (final e in raw) {
      final j = Map<String, dynamic>.from(e as Map);
      final until = j['paidUntil'];
      m[j['plate'] as String] = until == null ? null : DateTime.parse(until as String).toLocal();
    }
    return m;
  }

  List<ParkSession> get history {
    final cached = _historyCache;
    if (cached != null) return cached;
    final all = [..._localCheckIns, ..._serverParked].map(_overlay).toList();
    final out = <ParkSession>[];
    final seen = <String>{};
    for (final o in pending.reversed) {
      if (o.type != 'checkout') continue;
      final id = o.data['sessionId'] as String;
      final base = all.where((s) => s.id == id);
      if (base.isEmpty) continue;
      out.add(base.first.asExited(
        exitAt: DateTime.parse(o.data['exitAt'] as String).toLocal(),
        amount: o.data['amount'] as num,
        minutes: (o.data['minutes'] as num).toInt(),
      ));
      seen.add(id);
    }
    for (final h in _serverHistory) {
      if (!seen.contains(h.id)) out.add(_overlay(h));
    }
    return _historyCache = out;
  }

  /// Start of the current day: the latest 18-hour day (it stays current until the next vehicle starts a new one).
  DateTime? get currentDayStart {
    DateTime? best;
    for (final s in [...parked, ...history, ..._serverUnpaid]) {
      final d = s.dayStart ?? s.entryAt;
      if (best == null || d.isAfter(best)) best = d;
    }
    return best;
  }

  /// The day's total: only cash actually RECEIVED, for the vehicles logged in during the current 18-hour day.
  /// A vehicle that has not paid is on the Not Paid list; once it is paid its money counts in the day it was logged in.
  num get collectedToday {
    final day = currentDayStart;
    if (day == null) return 0;
    final seen = <String>{};
    num sum = 0;
    for (final s in [...parked, ...history, ..._serverUnpaid.map(_overlay)]) {
      if (!seen.add(s.id) || !(s.dayStart ?? s.entryAt).isAtSameMomentAs(day)) continue;
      sum += s.paidAmount;
    }
    return sum;
  }

  int get checkOutsToday => history.where((s) => s.exitAt != null && isToday(s.exitAt!)).length;

  ParkSession _localSession(PendingOp o, DateTime day) {
    final d = o.data;
    return ParkSession(
      id: o.sessionId,
      lotId: d['lotId'] as String,
      plate: o.plate,
      size: d['size'] as String,
      status: 'parked',
      entryAt: DateTime.parse((d['entryAt'] ?? d['capturedAt']) as String).toLocal(),
      ownerName: d['ownerName'] as String?,
      ownerPhone: d['ownerPhone'] as String?,
      hasPhoto: true,
      rates: lot!.rates,
      pending: true,
      parkingType: (d['parkingType'] ?? 'standard') as String,
      monthly: isMonthlyPlate(o.plate),
      paidAmount: (d['paidAmount'] ?? 0) as num,
      payments: (d['paid'] == true)
          ? [Payment((d['paidAmount'] ?? 0) as num, DateTime.parse(d['capturedAt'] as String).toLocal())]
          : <Payment>[],
      dayStart: day,
    );
  }

  // ---- start up ---------------------------------------------------------------------------------------------
  void _applyLots(List<dynamic> lotsJson) {
    final lots = lotsJson.map((e) => Lot.fromJson(Map<String, dynamic>.from(e as Map))).toList();
    if (lots.isEmpty) throw ApiException('No parking lot is assigned to your account. Ask your admin.');
    allLots = lots;
    lot = lots.firstWhere((l) => l.id == (lot?.id ?? me?['lotId']), orElse: () => lots.first);
  }

  void _startTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => refresh());
  }

  Future<void> bootstrap() async {
    loading = true;
    error = null;
    notifyListeners();
    unawaited(api.wake()); // start waking the server straight away while the screen opens
    try {
      // 1) This phone already has saved data: open at once (no waiting for the network), then update in the background.
      final cMe = await LocalStore.readJson(_k('me.json'));
      final cLots = await LocalStore.readJson(_k('lots.json'));
      if (cMe is Map && cLots is List && cLots.isNotEmpty) {
        me = Map<String, dynamic>.from(cMe);
        _applyLots(cLots);
        await _loadQueue();
        await _loadCache();
        loading = false;
        notifyListeners();
        _startTimer();
        unawaited(_goLive());
        return;
      }

      // 2) Very first time on this phone: it has to connect once.
      final r = await Future.wait<dynamic>([api.me(), api.lotsJson()]);
      me = Map<String, dynamic>.from(r[0] as Map);
      final lotsJson = r[1] as List<dynamic>;
      await LocalStore.writeJson(_k('me.json'), me!);
      await LocalStore.writeJson(_k('lots.json'), lotsJson);
      unawaited(api.sessionStart().catchError((_) {}));
      _applyLots(lotsJson);
      await _loadQueue();
      await _loadCache();
      notifyListeners();
      _startTimer();
      await refresh();
    } catch (e) {
      error = e.toString();
    }
    loading = false;
    notifyListeners();
  }

  /// Runs after the app opened from saved data: refreshes the account, then the lists.
  Future<void> _goLive() async {
    try {
      final r = await Future.wait<dynamic>([api.me(), api.lotsJson()]);
      me = Map<String, dynamic>.from(r[0] as Map);
      final lotsJson = r[1] as List<dynamic>;
      await LocalStore.writeJson(_k('me.json'), me!);
      await LocalStore.writeJson(_k('lots.json'), lotsJson);
      unawaited(api.sessionStart().catchError((_) {}));
      _applyLots(lotsJson);
      notifyListeners();
    } on OfflineException {
      offline = true; // keep working from the saved data
      notifyListeners();
    } on ApiException catch (e) {
      // the server refused this account (disabled, removed ...): stop and say why
      _timer?.cancel();
      me = null;
      lot = null;
      error = e.message;
      notifyListeners();
      return;
    } catch (_) {}
    await refresh();
  }

  Future<void> refresh() async {
    if (lot == null || _refreshing) return;
    _refreshing = true;
    try {
      await syncPending();
      try {
        final lotId = lot!.id;
        final r = await Future.wait<dynamic>([
          api.sessionsJson('parked', lotId: lotId),
          api.sessionsJson('exited', lotId: lotId),
          api.sessionsJson('unpaid', lotId: lotId),
          api.monthlyJson(lotId),
        ]);
        _serverParked = _parse(r[0] as List<dynamic>);
        _serverHistory = _parse(r[1] as List<dynamic>);
        _serverUnpaid = _parse(r[2] as List<dynamic>);
        final m = r[3];
        if (m is List<dynamic>) {
          _monthly = _parseMonthly(m);
          unawaited(LocalStore.writeJson(_k('monthly.json'), m).catchError((_) {}));
        }
        _parkedCache = null;
        _historyCache = null;
        _notPaidCache = null;
        _parkedScreenCache = null;
        _timesCache = null;
        _owedCache = null;
        offline = false;
        error = null;
        // saving the copy for offline use happens in the background so the screen is not kept waiting
        unawaited(LocalStore.writeJson(_k('parked.json'), r[0] as List<dynamic>).catchError((_) {}));
        unawaited(LocalStore.writeJson(_k('history.json'), r[1] as List<dynamic>).catchError((_) {}));
        unawaited(LocalStore.writeJson(_k('unpaid.json'), r[2] as List<dynamic>).catchError((_) {}));
      } on OfflineException {
        offline = true; // keep showing the last saved data
        error = null;
      } catch (e) {
        error = e.toString();
      }
    } finally {
      _refreshing = false;
    }
    notifyListeners();
  }

  List<ParkSession> _parse(List<dynamic> raw) => raw.map((e) => ParkSession.fromJson(Map<String, dynamic>.from(e as Map))).toList();

  Future<void> _loadCache() async {
    final p = await LocalStore.readJson(_k('parked.json'));
    final h = await LocalStore.readJson(_k('history.json'));
    if (_serverParked.isEmpty && p is List) _serverParked = _parse(p);
    if (_serverHistory.isEmpty && h is List) _serverHistory = _parse(h);
    final u = await LocalStore.readJson(_k('unpaid.json'));
    if (_serverUnpaid.isEmpty && u is List) _serverUnpaid = _parse(u);
    final m = await LocalStore.readJson(_k('monthly.json'));
    if (_monthly.isEmpty && m is List) _monthly = _parseMonthly(m);
  }

  // ---- the send-later queue ---------------------------------------------------------------------------------
  Future<void> _loadQueue() async {
    final q = await LocalStore.readJson(_k('queue.json'));
    pending = q is List ? q.map((e) => PendingOp.fromJson(Map<String, dynamic>.from(e as Map))).toList() : [];
    final r = await LocalStore.readJson(_k('rejected.json'));
    rejectedMsgs = r is Map ? r.map((k, v) => MapEntry(k as String, v.toString())) : {};
  }

  Future<void> _saveQueue() async {
    await LocalStore.writeJson(_k('queue.json'), pending.map((o) => o.toJson()).toList());
    await LocalStore.writeJson(_k('rejected.json'), rejectedMsgs);
  }

  Future<void> _send(PendingOp op) async {
    final d = op.data;
    if (op.type == 'checkin') {
      final bytes = await LocalStore.readBytes(_photoName(op));
      if (bytes == null) throw ApiException('The saved photo is missing.');
      await api.checkIn(
        plate: d['plate'] as String,
        size: d['size'] as String,
        lotId: d['lotId'] as String,
        ownerName: d['ownerName'] as String?,
        ownerPhone: d['ownerPhone'] as String?,
        photoBase64: base64Encode(bytes),
        plateSource: d['plateSource'] as String,
        detectedPlate: d['detectedPlate'] as String?,
        entryAt: d['entryAt'] == null ? null : DateTime.parse(d['entryAt'] as String),
        parkingType: (d['parkingType'] ?? 'standard') as String,
        clientId: op.id,
        capturedAt: DateTime.parse(d['capturedAt'] as String),
      );
    } else if (op.type == 'pay') {
      await api.pay(d['sessionId'] as String, at: DateTime.parse(d['at'] as String), amount: d['amount'] as num, clientId: op.id);
    } else {
      await api.checkOut(d['sessionId'] as String, exitAt: DateTime.parse(d['exitAt'] as String));
    }
  }

  /// Sends everything saved on the phone, oldest first. Stops quietly when there is still no connection.
  Future<void> syncPending() async {
    if (syncing || pending.isEmpty) return;
    syncing = true;
    notifyListeners();
    try {
      while (pending.isNotEmpty) {
        final op = pending.first;
        try {
          await _send(op);
        } on OfflineException {
          break; // still no (usable) connection: try again later, nothing is lost
        } on ApiException catch (e) {
          final already = (op.type == 'checkout' && e.message.contains('already been checked out')) || (op.type == 'pay' && e.message.contains('paid in full'));
          if (!already) {
            final what = op.type == 'checkin' ? 'Check-in' : (op.type == 'pay' ? 'Payment' : 'Check-out');
            rejectedMsgs[op.id] = '$what of ${op.plate} was not accepted: ${e.message}';
          }
        } catch (e) {
          rejectedMsgs[op.id] = '${op.type == 'checkin' ? 'Check-in' : (op.type == 'pay' ? 'Payment' : 'Check-out')} of ${op.plate} could not be sent: $e';
        }
        pending.removeAt(0);
        await LocalStore.delete(_photoName(op));
        await _saveQueue();
        notifyListeners();
      }
    } finally {
      syncing = false;
      notifyListeners();
    }
  }

  void dismissRejected() {
    rejectedMsgs = {};
    _saveQueue();
    notifyListeners();
  }

  // ---- actions used by the screens --------------------------------------------------------------------------
  /// Saves the check-in on the phone first (nothing can be lost), then tries to send it.
  /// Returns true if the server has it, false if it is saved and will be sent when the signal is back.
  /// Throws if the server refuses it (e.g. the plate is already parked).
  Future<bool> submitCheckIn({
    required String plate,
    required String size,
    String? ownerName,
    String? ownerPhone,
    required Uint8List photo,
    required String plateSource,
    String? detectedPlate,
    DateTime? entryAt,
    String parkingType = 'standard',
    required bool paid, // did the customer pay when checking in?
  }) async {
    final op = PendingOp(newClientId(), 'checkin', {
      'plate': plate,
      'size': size,
      'lotId': lot!.id,
      'ownerName': (ownerName ?? '').isEmpty ? null : ownerName,
      'ownerPhone': (ownerPhone ?? '').isEmpty ? null : ownerPhone,
      'plateSource': plateSource,
      'detectedPlate': detectedPlate,
      'entryAt': isAdmin ? entryAt?.toUtc().toIso8601String() : null, // only admin accounts can back-date
      'parkingType': parkingType,
      'paid': paid,
      'paidAmount': paid ? firstFee(size, parkingType, plate) : 0,
      'capturedAt': DateTime.now().toUtc().toIso8601String(),
    });
    await LocalStore.writeBytes(_photoName(op), photo);
    pending.add(op);
    await _saveQueue();
    notifyListeners();

    // wait a little for the server; on a weak connection the sending carries on in the background
    await syncPending().timeout(const Duration(seconds: 25), onTimeout: () {});
    final refused = rejectedMsgs.remove(op.id);
    if (refused != null) {
      await _saveQueue();
      notifyListeners();
      throw ApiException(refused.replaceFirst(RegExp(r'^Check-in of \w+ was not accepted: '), ''));
    }
    final sent = !pending.any((o) => o.id == op.id);
    if (sent) unawaited(refresh());
    return sent;
  }

  Quote _quoteAt(ParkSession s, DateTime at) =>
      stayQuote(s.entryAt, at, s.size, s.rates ?? lot!.rates, parkingType: s.parkingType, monthly: s.monthly);

  /// A price quote that needs no internet (includes what is already paid and what is still owed).
  Quote localQuote(ParkSession s) {
    final q = _quoteAt(s, s.exitAt ?? DateTime.now());
    final b = q.amount - s.paidAmount;
    return Quote(q.minutes, q.blocks, q.ratePerBlock, q.amount, q.nextIncreaseAt, paidAmount: s.paidAmount, balance: b > 0 ? b : 0);
  }

  /// Records the cash received for a vehicle (parked or already gone) and settles what it owed.
  Future<PayOutcome> pay(ParkSession s, {num? amount}) async {
    final owed = balanceOf(s);
    final received = (amount == null || amount > owed) ? owed : amount; // never more than what is owed; less = part payment
    final id = newClientId(); // the same id is used if it has to be re-sent, so it is never recorded twice
    if (pending.isEmpty && !s.pending) {
      try {
        final got = await api.pay(s.id, amount: received, clientId: id).timeout(const Duration(seconds: 20));
        await refresh();
        return PayOutcome(got, true);
      } on OfflineException {
        // fall through: save it on the phone
      } on TimeoutException {
        // fall through (if the server did get it, the re-send with the same id is recognised and not recorded twice)
      }
    }
    pending.add(PendingOp(id, 'pay', {
      'sessionId': s.id,
      'plate': s.plate,
      'at': DateTime.now().toUtc().toIso8601String(),
      'amount': received,
    }));
    await _saveQueue();
    notifyListeners();
    await syncPending().timeout(const Duration(seconds: 25), onTimeout: () {});
    return PayOutcome(received, pending.isEmpty);
  }

  /// Checks a car out = the vehicle has left the parking. This is NOT linked to payment: anything still owed stays on
  /// the Not Paid list. Without a connection it is saved on the phone and sent later with the real time.
  Future<CheckoutOutcome> checkOut(ParkSession s) async {
    if (pending.isEmpty && !s.pending) {
      try {
        // on a weak connection do not make the attendant wait long: after 20s it is saved on the phone instead
        final q = await api.checkOut(s.id).timeout(const Duration(seconds: 20));
        await refresh();
        return CheckoutOutcome(q, true);
      } on OfflineException {
        // fall through: save it on the phone
      } on TimeoutException {
        // fall through (if the server did get it, the later send is ignored as "already checked out")
      }
    }
    final now = DateTime.now();
    final fee = _quoteAt(s, now);
    final owing = fee.amount - s.paidAmount;
    final q = Quote(fee.minutes, fee.blocks, fee.ratePerBlock, fee.amount, null, paidAmount: s.paidAmount, balance: owing > 0 ? owing : 0);
    pending.add(PendingOp(newClientId(), 'checkout', {
      'sessionId': s.id,
      'plate': s.plate,
      'exitAt': now.toUtc().toIso8601String(),
      'amount': q.amount,
      'minutes': q.minutes,
    }));
    await _saveQueue();
    notifyListeners();
    await syncPending().timeout(const Duration(seconds: 25), onTimeout: () {});
    return CheckoutOutcome(q, pending.isEmpty);
  }

  /// The plate photo of a check-in that is still waiting on this phone.
  Future<String?> localPhoto(ParkSession s) async {
    for (final o in pending) {
      if (o.type == 'checkin' && o.sessionId == s.id) {
        final b = await LocalStore.readBytes(_photoName(o));
        return b == null ? null : base64Encode(b);
      }
    }
    return null;
  }

  /// Admins can work in any lot they manage; attendants only ever have their own.
  Future<void> selectLot(Lot l) async {
    if (!isAdmin || l.id == lot?.id) return;
    lot = l;
    _serverParked = [];
    _serverHistory = [];
    _serverUnpaid = [];
    notifyListeners();
    await refresh();
  }

  void reset() {
    _timer?.cancel();
    me = null;
    lot = null;
    allLots = [];
    _serverParked = [];
    _serverHistory = [];
    _serverUnpaid = [];
    _monthly = {};
    _parkedCache = null;
    _historyCache = null;
    _notPaidCache = null;
    _parkedScreenCache = null;
    _timesCache = null;
    _owedCache = null;
    pending = [];
    rejectedMsgs = {};
    offline = false;
    error = null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
