import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../api_service.dart';
import '../app_state.dart';
import '../models.dart';
import '../offline.dart';
import '../theme.dart';
import '../utils.dart';
import '../widgets/plate_badge.dart';
import '../widgets/status_tag.dart';

class SessionDetailScreen extends StatefulWidget {
  final ParkSession session;
  const SessionDetailScreen({super.key, required this.session});
  @override
  State<SessionDetailScreen> createState() => _SessionDetailScreenState();
}

class _SessionDetailScreenState extends State<SessionDetailScreen> {
  Quote? _quote;
  String? _photo;
  bool _busy = false;
  String? _err;
  Timer? _timer;
  bool _estimated = false; // price worked out on the phone (no connection)

  ParkSession get s => widget.session;
  bool get parked => s.status == 'parked';

  @override
  void initState() {
    super.initState();
    final state = context.read<AppState>();
    if (s.pending) {
      state.localPhoto(s).then((p) => mounted ? setState(() => _photo = p) : null).catchError((_) {});
    } else {
      state.api.photo(s.id).then((p) => mounted ? setState(() => _photo = p) : null).catchError((_) {});
    }
    if (parked) {
      _quote = state.localQuote(s); // show a price at once; replaced by the server's figure when it arrives
      _estimated = true;
      _loadQuote();
      _timer = Timer.periodic(const Duration(seconds: 30), (_) => _loadQuote());
    }
  }

  Future<void> _loadQuote() async {
    final state = context.read<AppState>();
    if (s.pending) {
      if (mounted) setState(() { _quote = state.localQuote(s); _estimated = true; });
      return;
    }
    try {
      final q = await state.api.quote(s.id);
      if (mounted) setState(() { _quote = q; _estimated = false; _err = null; });
    } on OfflineException {
      // no signal: quote from the phone so the attendant is never stuck
      if (mounted) setState(() { _quote = state.localQuote(s); _estimated = true; });
    } catch (e) {
      if (mounted) setState(() => _err = e.toString());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  num get _fee => parked ? (_quote?.amount ?? 0) : (s.amount ?? 0);
  num get _owed {
    final b = _fee - s.paidAmount;
    return b > 0 ? b : 0;
  }

  Future<void> _sheet({required String title, required String big, required Color bigColor, required String line, required bool sent}) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: Brand.surface,
      isDismissible: false,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (_) => Padding(
        padding: const EdgeInsets.all(28),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.check_circle_rounded, color: Brand.accent, size: 64),
          const SizedBox(height: 12),
          Text(title, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
          const SizedBox(height: 10),
          PlateBadge(s.plate),
          const SizedBox(height: 18),
          Text(big, style: TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: bigColor)),
          const SizedBox(height: 4),
          Text(line, textAlign: TextAlign.center, style: const TextStyle(color: Brand.muted)),
          if (!sent) ...[
            const SizedBox(height: 10),
            const Text('Saved on this phone - it will be sent when the signal is back.', textAlign: TextAlign.center, style: TextStyle(color: Brand.amber, fontSize: 12, fontWeight: FontWeight.w600)),
          ],
          const SizedBox(height: 24),
          FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
        ]),
      ),
    );
  }

  /// Asks how much cash was received (the full balance by default; paying only part of it is fine).
  Future<num?> _askAmount(num owed) {
    final c = TextEditingController(text: owed.round().toString());
    String? bad;
    return showDialog<num>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('Amount received'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Owed: ${ugx(owed)}', style: const TextStyle(color: Brand.muted)),
            const SizedBox(height: 10),
            TextField(
              controller: c,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: 'Cash received (UGX)', errorText: bad),
            ),
            const SizedBox(height: 10),
            Wrap(spacing: 8, children: [
              ActionChip(label: const Text('Half'), onPressed: () => setD(() => c.text = (owed / 2).round().toString())),
              ActionChip(label: const Text('Full'), onPressed: () => setD(() => c.text = owed.round().toString())),
            ]),
            const SizedBox(height: 6),
            const Text('If the customer pays only part, the rest stays on the Not Paid list.', style: TextStyle(color: Brand.muted, fontSize: 12)),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            TextButton(
              onPressed: () {
                final v = num.tryParse(c.text.replaceAll(RegExp(r'[^0-9]'), ''));
                if (v == null || v <= 0) return setD(() => bad = 'Enter an amount');
                if (v > owed) return setD(() => bad = 'More than the ${ugx(owed)} owed');
                Navigator.pop(ctx, v);
              },
              child: const Text('Record payment'),
            ),
          ],
        ),
      ),
    );
  }

  /// Cash received for this vehicle (it is parked or has already left). Full or part payment.
  Future<void> _collect() async {
    final owing = _owed;
    final amount = await _askAmount(owing);
    if (amount == null || !mounted) return;
    setState(() {
      _busy = true;
      _err = null;
    });
    final state = context.read<AppState>();
    try {
      final out = await state.pay(s, amount: amount);
      if (!mounted) return;
      final left = owing - out.amount;
      await _sheet(
        title: 'Payment recorded',
        big: ugx(out.amount),
        bigColor: Brand.accent,
        line: left > 0 ? 'Part payment from ${s.plate} · still owes ${ugx(left)}' : 'Cash received for ${s.plate} · paid in full',
        sent: out.sent,
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      setState(() => _err = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// The vehicle is leaving the parking. This is NOT about payment.
  Future<void> _checkOut() async {
    final owing = _owed;
    if (owing > 0) {
      final go = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Not paid yet'),
          content: Text('${s.plate} still owes ${ugx(owing)}. You can still check it out, but it stays on the Not Paid list until the money is collected.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Check out anyway')),
          ],
        ),
      );
      if (go != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _err = null;
    });
    final state = context.read<AppState>();
    try {
      final out = await state.checkOut(s);
      final q = out.quote;
      if (!mounted) return;
      await _sheet(
        title: 'Vehicle has left',
        big: q.balance > 0 ? 'Owes ${ugx(q.balance)}' : 'Paid in full',
        bigColor: q.balance > 0 ? Brand.danger : Brand.accent,
        line: '${durationText(q.minutes)} parked${q.balance > 0 ? ' · stays on the Not Paid list' : ''}',
        sent: out.sent,
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      setState(() => _err = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final q = _quote;
    final nextIn = q?.nextIncreaseAt?.difference(DateTime.now());
    final owed = _owed;
    return Scaffold(
      appBar: AppBar(title: Text(parked ? 'Vehicle' : 'Record')),
      body: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 40), children: [
        Center(child: PlateBadge(s.plate, size: 30)),
        const SizedBox(height: 10),
        Center(child: SessionTag(s)),
        const SizedBox(height: 18),
        if (_photo != null)
          ClipRRect(borderRadius: BorderRadius.circular(20), child: Image.memory(base64Decode(_photo!), height: 190, width: double.infinity, fit: BoxFit.cover)),
        const SizedBox(height: 16),
        _row('Vehicle', s.sizeLabel),
        if (s.isDayParking) _row('Parking', 'Day parking (flat fee)'),
        if (s.monthly && !s.isDayParking) _row('Billing', 'Monthly car · ${ugx(monthlyNightRate)} per night'),
        _row('Checked in', timeText(s.entryAt)),
        if (s.exitAt != null) _row('Checked out', timeText(s.exitAt!)),
        if (s.ownerName != null) _row('Owner', s.ownerName!),
        if (s.ownerPhone != null) _row('Phone', s.ownerPhone!),
        const SizedBox(height: 14),
        if (parked) ...[
          Container(
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              gradient: const LinearGradient(colors: [Color(0xFF1C3A6B), Color(0xFF0F2447)]),
            ),
            child: q == null
                ? const Center(child: Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator()))
                : Column(children: [
                    Text(_estimated ? 'Parking fee so far (worked out on this phone)' : 'Parking fee so far', style: const TextStyle(color: Color(0xFF9FB0CF))),
                    const SizedBox(height: 4),
                    Text(ugx(q.amount), style: const TextStyle(fontSize: 34, fontWeight: FontWeight.w900, color: Colors.white, letterSpacing: -1)),
                    const SizedBox(height: 6),
                    Text('${durationText(q.minutes)} parked · ${q.blocks} × ${ugx(q.ratePerBlock)}', style: const TextStyle(color: Colors.white70)),
                    const SizedBox(height: 12),
                    Text('Paid ${ugx(s.paidAmount)}', style: const TextStyle(color: Brand.accent, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(owed > 0 ? 'Owes ${ugx(owed)}' : 'Paid in full', style: TextStyle(color: owed > 0 ? Brand.danger : Brand.accent, fontWeight: FontWeight.w900, fontSize: 20)),
                    if (nextIn != null && !nextIn.isNegative) ...[
                      const SizedBox(height: 10),
                      Text('Next charge in ${durationText(nextIn.inMinutes + 1)}', style: const TextStyle(color: Brand.amber, fontSize: 12, fontWeight: FontWeight.w600)),
                    ],
                  ]),
          ),
          if (_err != null) Padding(padding: const EdgeInsets.only(top: 14), child: Text(_err!, style: const TextStyle(color: Brand.danger), textAlign: TextAlign.center)),
          const SizedBox(height: 18),
          if (q != null && owed > 0) ...[
            FilledButton.icon(
              onPressed: _busy ? null : _collect,
              icon: const Icon(Icons.payments_rounded),
              label: Text('Collect (owes ${ugx(owed)})'),
            ),
            const SizedBox(height: 10),
          ],
          OutlinedButton.icon(
            onPressed: (_busy || q == null) ? null : _checkOut,
            icon: _busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5)) : const Icon(Icons.logout_rounded),
            label: const Text('Vehicle is leaving - check out'),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(54), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
          ),
        ] else ...[
          _row('Time parked', durationText(s.minutes ?? 0)),
          _row('Parking fee', ugx(s.amount ?? 0)),
          _row('Paid', ugx(s.paidAmount)),
          _row('Still owed', owed > 0 ? ugx(owed) : 'Nothing'),
          if (_err != null) Padding(padding: const EdgeInsets.only(top: 14), child: Text(_err!, style: const TextStyle(color: Brand.danger), textAlign: TextAlign.center)),
          if (owed > 0) ...[
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: _busy ? null : _collect,
              icon: _busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5)) : const Icon(Icons.payments_rounded),
              label: Text('Collect (owes ${ugx(owed)})'),
            ),
          ],
        ],
      ]),
    );
  }

  Widget _row(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Text(k, style: const TextStyle(color: Brand.muted)),
          Flexible(child: Text(v, textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w700))),
        ]),
      );
}
