import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'config.dart';
import 'models.dart';

class ApiException implements Exception {
  final String message;
  ApiException(this.message);
  @override
  String toString() => message;
}

/// No signal, a very slow connection, or the server still waking up.
/// Nothing is wrong with the request itself: keep it and try again later.
class OfflineException extends ApiException {
  OfflineException(super.message);
}

class ApiService {
  static const _timeout = Duration(seconds: 30); // slow mobile networks / Render free tier waking up
  static const _uploadTimeout = Duration(seconds: 120); // photo uploads on weak signal

  /// One shared connection pool for the whole app. Re-using a connection skips the slow DNS + TLS set-up that
  /// used to be repeated on EVERY request, and a connection that cannot be opened fails after 15 seconds
  /// (so we retry at once) instead of hanging for a minute on a poor network.
  static final http.Client _client = IOClient(HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = 6);

  /// Wakes the server up (the free Render plan sleeps when idle) while the app is still opening. Never throws.
  Future<void> wake() async {
    try {
      await _client.get(Uri.parse('$apiBaseUrl/health')).timeout(const Duration(seconds: 60));
    } catch (_) {}
  }

  Future<dynamic> _req(String method, String path, {Object? body, Duration? timeout, int retries = 0}) async {
    var attempt = 0;
    while (true) {
      try {
        return await _once(method, path, body: body, timeout: timeout ?? _timeout);
      } on OfflineException {
        if (attempt >= retries) rethrow;
        attempt++;
        await Future.delayed(Duration(milliseconds: 1000 * attempt));
      }
    }
  }

  Future<dynamic> _once(String method, String path, {Object? body, required Duration timeout}) async {
    try {
      final token = await FirebaseAuth.instance.currentUser?.getIdToken();
      final headers = {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'};
      final uri = Uri.parse('$apiBaseUrl$path');
      final http.Response r = method == 'GET'
          ? await _client.get(uri, headers: headers).timeout(timeout)
          : await _client.post(uri, headers: headers, body: jsonEncode(body ?? {})).timeout(timeout);
      // gateway errors = the server is starting up / unreachable; an expired sign-in must not discard saved work
      if (r.statusCode == 502 || r.statusCode == 503 || r.statusCode == 504 || r.statusCode == 429) {
        throw OfflineException('The server is not reachable right now.');
      }
      if (r.statusCode == 401) throw OfflineException('Your sign-in needs refreshing. Check your connection.');
      dynamic data;
      try {
        data = r.body.isEmpty ? null : jsonDecode(r.body);
      } on FormatException {
        data = null;
      }
      if (r.statusCode >= 400) {
        throw ApiException(data is Map && data['error'] != null ? data['error'].toString() : 'Request failed (${r.statusCode})');
      }
      return data;
    } on TimeoutException {
      throw OfflineException('The connection is too slow right now.');
    } on SocketException {
      throw OfflineException('No internet connection.');
    } on HandshakeException {
      throw OfflineException('No stable internet connection.');
    } on TlsException {
      throw OfflineException('No stable internet connection.');
    } on HttpException {
      throw OfflineException('The connection was interrupted.');
    } on http.ClientException {
      throw OfflineException('No internet connection.');
    } on FirebaseAuthException catch (e) {
      if (e.code == 'network-request-failed') throw OfflineException('No internet connection.');
      throw ApiException(e.message ?? 'Sign-in problem. Please sign in again.');
    }
  }

  Future<Map<String, dynamic>> me() async => Map<String, dynamic>.from(await _req('GET', '/api/me', retries: 3));
  Future<void> sessionStart() async => _req('POST', '/api/me/session-start');

  Future<List<dynamic>> lotsJson() async => (await _req('GET', '/api/lots', retries: 3)) as List;
  Future<List<Lot>> lots() async => (await lotsJson()).map((e) => Lot.fromJson(Map<String, dynamic>.from(e))).toList();

  Future<List<dynamic>> sessionsJson(String status, {String? lotId, String? search}) async {
    final q = 'status=$status${lotId != null ? '&lotId=$lotId' : ''}${search != null && search.isNotEmpty ? '&q=${Uri.encodeQueryComponent(search)}' : ''}';
    return (await _req('GET', '/api/sessions?$q', retries: 3)) as List;
  }

  Future<List<ParkSession>> sessions(String status, {String? lotId, String? search}) async =>
      (await sessionsJson(status, lotId: lotId, search: search)).map((e) => ParkSession.fromJson(Map<String, dynamic>.from(e))).toList();

  /// Registered monthly payers of a lot. Returns null when it cannot be fetched (the phone keeps its saved copy).
  Future<List<dynamic>?> monthlyJson(String lotId) async {
    try {
      return (await _req('GET', '/api/monthly?lotId=$lotId', retries: 1)) as List;
    } catch (_) {
      return null;
    }
  }

  Future<String?> photo(String id) async => (await _req('GET', '/api/sessions/$id', retries: 1) as Map)['photo'] as String?;

  /// `clientId` makes this safe to retry: the server keeps only the first copy.
  Future<ParkSession> checkIn({
    required String plate,
    required String size,
    String? lotId,
    String? ownerName,
    String? ownerPhone,
    String? photoBase64,
    required String plateSource,
    String? detectedPlate,
    DateTime? entryAt,
    String parkingType = 'standard',
    bool paid = false, // did the customer pay when checking in?
    String? clientId,
    DateTime? capturedAt,
  }) async {
    final r = await _req('POST', '/api/sessions/check-in', timeout: _uploadTimeout, body: {
      'plate': plate,
      'size': size,
      if (lotId != null) 'lotId': lotId,
      if (ownerName != null && ownerName.isNotEmpty) 'ownerName': ownerName,
      if (ownerPhone != null && ownerPhone.isNotEmpty) 'ownerPhone': ownerPhone,
      if (photoBase64 != null) 'photoBase64': photoBase64,
      'plateSource': plateSource,
      if (detectedPlate != null) 'detectedPlate': detectedPlate,
      if (entryAt != null) 'entryAt': entryAt.toUtc().toIso8601String(),
      'parkingType': parkingType,
      'paid': paid,
      if (clientId != null) 'clientId': clientId,
      if (capturedAt != null) 'capturedAt': capturedAt.toUtc().toIso8601String(),
    });
    return ParkSession.fromJson(Map<String, dynamic>.from(r));
  }

  Future<Quote> quote(String id) async => Quote.fromJson(Map<String, dynamic>.from(await _req('GET', '/api/sessions/$id/quote')));

  /// `exitAt` = the time the vehicle really left (only needed when sending late). Check-out is not linked to payment.
  Future<Quote> checkOut(String id, {DateTime? exitAt}) async => Quote.fromJson(Map<String, dynamic>.from(
      await _req('POST', '/api/sessions/$id/check-out', body: {if (exitAt != null) 'exitAt': exitAt.toUtc().toIso8601String()})));

  /// Records the cash received for a vehicle and returns the amount. `at` = when it was really received (only needed when sending late).
  /// `amount` = how much was received (leave it out for the full balance; part of it is fine, the rest stays owing).
  /// `clientId` makes a retry safe: the same payment is never recorded twice.
  Future<num> pay(String id, {DateTime? at, num? amount, String? clientId}) async {
    final r = await _req('POST', '/api/sessions/$id/pay', body: {
      if (at != null) 'at': at.toUtc().toIso8601String(),
      if (amount != null) 'amount': amount,
      if (clientId != null) 'clientId': clientId,
    });
    return (r as Map)['amount'] as num;
  }
}
