import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:path_provider/path_provider.dart';
import 'models.dart';

/// Tiny storage inside the app's private folder: saved data + photos that are waiting to be sent.
class LocalStore {
  static Directory? _dir;

  static Future<Directory> _root() async {
    final existing = _dir;
    if (existing != null) return existing;
    final base = await getApplicationSupportDirectory();
    final d = Directory('${base.path}/parkfame');
    if (!await d.exists()) await d.create(recursive: true);
    _dir = d;
    return d;
  }

  static Future<File> _file(String name) async => File('${(await _root()).path}/$name');

  static Future<void> writeJson(String name, Object data) async {
    final f = await _file(name);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(data), flush: true);
    await tmp.rename(f.path);
  }

  static Future<dynamic> readJson(String name) async {
    try {
      final f = await _file(name);
      if (!await f.exists()) return null;
      return jsonDecode(await f.readAsString());
    } catch (_) {
      return null;
    }
  }

  static Future<void> writeBytes(String name, List<int> bytes) async {
    final f = await _file(name);
    await f.writeAsBytes(bytes, flush: true);
  }

  static Future<List<int>?> readBytes(String name) async {
    try {
      final f = await _file(name);
      if (!await f.exists()) return null;
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  static Future<void> delete(String name) async {
    try {
      final f = await _file(name);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}

/// A random id for one action. The server uses it to ignore duplicates, so retrying is always safe.
String newClientId() {
  final r = math.Random.secure();
  const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return List.generate(20, (_) => chars[r.nextInt(chars.length)]).join();
}

/// A check-in or check-out saved on the phone, waiting for a connection.
class PendingOp {
  final String id; // client id
  final String type; // 'checkin' | 'checkout'
  final Map<String, dynamic> data;
  PendingOp(this.id, this.type, this.data);

  /// The server stores a check-in under this id, so the phone and server agree on it.
  String get sessionId => type == 'checkin' ? 'c_$id' : data['sessionId'] as String;
  String get plate => (data['plate'] ?? '') as String;

  Map<String, dynamic> toJson() => {'id': id, 'type': type, 'data': data};
  factory PendingOp.fromJson(Map<String, dynamic> j) =>
      PendingOp(j['id'] as String, j['type'] as String, Map<String, dynamic>.from(j['data'] as Map));
}

/// Fixed tariff, same as the server (backend/src/billing.ts): bike 1,000 and car 2,000 per block.
const fixedRates = {'motorcycle': 1000, 'small': 2000};
const dayParkingFlat = 1000;
const longStayDays = 30; // after this many days every further block is 24 hours
const longStayBlockHours = 24;

/// A monthly car pays this much for every night (every started 24 hours).
const int monthlyNightRate = 2000;

/// Fee for a whole stay. Customers pay when they check in, so the first block is always due: no free grace
/// and never less than one block. Mirrors the server (`stayFee`). Monthly cars: UGX 2,000 per night.
Quote stayQuote(DateTime entry, DateTime end, String size, RateConfig cfg, {String parkingType = 'standard', bool monthly = false}) {
  final minEnd = entry.add(const Duration(minutes: 1));
  final e = end.isBefore(minEnd) ? minEnd : end;
  if (monthly && parkingType != 'day') {
    final minutes = (e.difference(entry).inSeconds / 60).ceil();
    final nights = math.max(1, (minutes / 1440).ceil());
    return Quote(minutes, nights, monthlyNightRate, nights * monthlyNightRate, entry.add(Duration(minutes: nights * 1440)));
  }
  final noGrace = RateConfig(cfg.blockHours, 0, cfg.sizes, overstayHours: cfg.overstayHours, longStayDays: cfg.longStayDays, longStayBlockHours: cfg.longStayBlockHours);
  return calcQuote(entry, e, size, noGrace, parkingType: parkingType);
}

/// Same billing rules as the server (backend/src/billing.ts), so the phone can quote a price without internet.
Quote calcQuote(DateTime entry, DateTime exit, String size, RateConfig cfg, {String parkingType = 'standard'}) {
  final ms = exit.millisecondsSinceEpoch - entry.millisecondsSinceEpoch;
  final minutes = ms <= 0 ? 0 : (ms / 60000).ceil();
  if (parkingType == 'day') return Quote(minutes, 1, dayParkingFlat, dayParkingFlat, null);

  final num rate = fixedRates[size] ?? fixedRates['small']!; // older records of other vehicle types bill as a car
  final blockMin = cfg.blockHours * 60;
  final windowMin = (cfg.overstayHours * 60).round();
  DateTime at(int m) => entry.add(Duration(minutes: m));

  if (minutes <= cfg.graceMinutes) return Quote(minutes, 0, rate, 0, at(cfg.graceMinutes));

  final int stdBlocks = 1 + math.max<int>(0, ((minutes - windowMin) / blockMin).ceil() - 1);
  final int stdMax = ((longStayDays * 1440) / blockMin).ceil();
  final int paidUntil = stdMax * blockMin;
  final int longMin = longStayBlockHours * 60;
  final int blocksStd = math.min<int>(stdBlocks, stdMax);
  final int longBlocks = minutes > paidUntil + windowMin ? ((minutes - paidUntil - windowMin) / longMin).ceil() : 0;
  final int blocks = blocksStd + longBlocks;
  final int next = blocksStd >= stdMax ? paidUntil + windowMin + longBlocks * longMin : blocksStd * blockMin + windowMin;
  return Quote(minutes, blocks, rate, blocks * rate, at(next));
}
