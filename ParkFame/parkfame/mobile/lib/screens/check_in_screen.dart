import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../app_state.dart';
import '../models.dart';
import '../offline.dart';
import '../plate_scanner.dart';
import '../theme.dart';
import '../utils.dart';
import '../widgets/status_tag.dart';

class CheckInScreen extends StatefulWidget {
  const CheckInScreen({super.key});
  @override
  State<CheckInScreen> createState() => _CheckInScreenState();
}

class _CheckInScreenState extends State<CheckInScreen> {
  final _scanner = PlateScanner();
  final _plate = TextEditingController();
  final _name = TextEditingController();
  final _phone = TextEditingController();
  Uint8List? _bytes;

  // Step 1: what is parking?  'bike' | 'car'
  String? _type;

  bool _scanning = false, _busy = false;
  String? _hint, _err;
  bool _hintOk = false;
  String? _detected; // what the scanner read
  bool _manual = false; // only unlocked after a failed scan, or after too many retakes

  // The 3rd photo (1st photo + 2 retakes) forces manual entry: the photo stays, and the entry
  // is flagged to the admin like any manual entry.
  static const _manualOnPhoto = 3;
  int _photos = 0; // number of plate photos taken so far in this check-in
  bool _forcedManual = false;

  // Standard (billed per block) or day parking (flat UGX 1,000)
  String _parking = 'standard';

  // Payment is taken at check-in: null = not chosen yet
  bool? _paid;

  // Back-dating (admin accounts only): the car was already parked before it was logged in the app
  bool _backdate = false;
  DateTime? _entryAt;

  // Only three vehicle types. 'small' is the stored rate key for Car.
  String get _size => _type == 'bike' ? 'motorcycle' : 'small';

  @override
  void dispose() {
    _scanner.dispose();
    _plate.dispose();
    _name.dispose();
    _phone.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _err = null;
    });
    try {
      final r = await _scanner.scan();
      if (r == null) return;
      final bytes = await r.image.readAsBytes();
      _photos++;
      final tooManyRetakes = _photos >= _manualOnPhoto;
      if (tooManyRetakes) _forcedManual = true;
      setState(() {
        _bytes = bytes; // the latest photo is always kept
        _manual = _forcedManual;
        _detected = r.plate;
        if (r.plate != null) {
          _plate.text = r.plate!;
          if (r.sure) {
            _hint = 'Plate read by the scanner and locked. Wrong? Retake the photo.';
            _hintOk = true;
          } else {
            _hint = 'Read as ${r.plate}. Compare it with the photo - if it is not exactly right, retake the photo.';
            _hintOk = false;
          }
        } else {
          _plate.clear();
          _hint = 'Could not read the plate. Retake the photo (get closer, avoid glare), or enter it manually (this is flagged to your admin).';
          _hintOk = false;
        }
        if (_forcedManual) {
          _hint = 'Too many retakes: type the plate exactly as on the vehicle. The photo is kept and your admin will see this flagged.';
          _hintOk = false;
        }
      });
      if (tooManyRetakes && mounted) {
        setState(() => _scanning = false);
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (c) => AlertDialog(
            title: const Text('Enter the plate manually'),
            content: const Text('The photo has been retaken too many times. Please type the number plate yourself, exactly as it is on the vehicle. The photo is kept and your admin will see this entry flagged as manual.'),
            actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Enter plate'))],
          ),
        );
      }
    } catch (e) {
      setState(() => _err = 'Camera error: $e');
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _pickEntry() async {
    final now = DateTime.now();
    final start = _entryAt ?? now;
    final d = await showDatePicker(
      context: context,
      initialDate: start.isAfter(now) ? now : start,
      firstDate: now.subtract(const Duration(days: 400)),
      lastDate: now,
      helpText: 'Date the car arrived',
    );
    if (d == null || !mounted) {
      if (_entryAt == null && mounted) setState(() => _backdate = false);
      return;
    }
    final t = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(start), helpText: 'Time the car arrived');
    if (t == null || !mounted) {
      if (_entryAt == null && mounted) setState(() => _backdate = false);
      return;
    }
    var dt = DateTime(d.year, d.month, d.day, t.hour, t.minute);
    if (dt.isAfter(now)) dt = now;
    setState(() => _entryAt = dt);
  }

  Future<void> _submit() async {
    final plate = _plate.text.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    if (_type == null) return setState(() => _err = 'Choose what is parking: Bike or Car.');
    if (_bytes == null) return setState(() => _err = 'Take a photo of the number plate first.');
    if (!_manual && _detected == null) return setState(() => _err = 'Scan the number plate first.');
    if (plate.length < 3 || plate.length > 20) return setState(() => _err = 'Enter a valid number plate (3 to 20 letters/digits).');
    if (_backdate && _entryAt == null) return setState(() => _err = 'Choose the time the car arrived.');
    if (_paid == null) return setState(() => _err = 'Choose whether the customer has paid: Paid or Not paid.');
    if (base64Encode(_bytes!).length > 880000) return setState(() => _err = 'The photo is too large. Retake it a little further from the plate.');
    setState(() {
      _busy = true;
      _err = null;
    });
    final state = context.read<AppState>();
    try {
      // saved on the phone first, then sent; on a weak connection it keeps sending in the background
      final sent = await state.submitCheckIn(
        plate: plate,
        size: _size,
        ownerName: _name.text.trim(),
        ownerPhone: _phone.text.trim(),
        photo: _bytes!,
        plateSource: _manual ? 'manual' : 'scan',
        detectedPlate: _detected,
        entryAt: state.isAdmin && _backdate ? _entryAt : null, // the server also refuses back-dating from non-admins
        parkingType: _parking,
        paid: _paid!,
      );
      if (!mounted) return;
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        backgroundColor: sent ? Brand.accent : Brand.amber,
        duration: Duration(seconds: sent ? 3 : 6),
        content: Text(sent ? '$plate logged in ✔ ${_paid! ? '(paid)' : '(NOT PAID)'}' : '$plate saved on this phone - it will send when the signal is back',
            style: const TextStyle(color: Brand.navy, fontWeight: FontWeight.w700)),
      ));
    } catch (e) {
      setState(() => _err = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _label(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(t, style: const TextStyle(color: Brand.muted, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1)),
      );

  @override
  Widget build(BuildContext context) {
    final state = context.read<AppState>();
    final lot = state.lot!;
    final rates = lot.rates;
    final isAdmin = state.isAdmin;
    final day = _parking == 'day';
    return Scaffold(
      appBar: AppBar(title: const Text('Log vehicle in')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
        children: [
          // ---- Step 1: what is parking? ------------------------------------
          _label('1 · WHAT IS PARKING?'),
          Row(children: [
            Expanded(child: _typeTile('bike', 'Bike', Icons.two_wheeler_rounded, day ? 'Flat' : ugx(fixedRates['motorcycle']!))),
            const SizedBox(width: 10),
            Expanded(child: _typeTile('car', 'Car', Icons.directions_car_rounded, day ? 'Flat' : ugx(fixedRates['small']!))),
          ]),
          const SizedBox(height: 22),

          // ---- Step 2: scan the plate ---------------------------------------
          if (_type != null) ...[
            _label('2 · SCAN THE NUMBER PLATE'),
            GestureDetector(
              onTap: _scanning ? null : _scan,
              child: Container(
                height: 210,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: Brand.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: _bytes == null ? Brand.accent.withValues(alpha: .5) : Colors.transparent, width: 1.5),
                ),
                child: Stack(fit: StackFit.expand, children: [
                  if (_bytes != null) Image.memory(_bytes!, fit: BoxFit.cover),
                  if (_bytes == null)
                    const Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(Icons.document_scanner_rounded, size: 54, color: Brand.accent),
                      SizedBox(height: 10),
                      Text('Scan number plate', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                      SizedBox(height: 4),
                      Text('Tap to open the camera · fill the frame with the plate', style: TextStyle(color: Brand.muted, fontSize: 12)),
                    ]),
                  if (_bytes != null)
                    Positioned(
                      right: 12,
                      bottom: 12,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
                        child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.refresh_rounded, size: 16), SizedBox(width: 6), Text('Retake', style: TextStyle(fontWeight: FontWeight.w700))]),
                      ),
                    ),
                  if (_scanning) Container(color: Colors.black54, child: const Center(child: CircularProgressIndicator())),
                ]),
              ),
            ),
            const SizedBox(height: 20),
          ],

          // ---- Step 3: the rest ---------------------------------------------
          if (_type != null && _bytes != null) ...[
            _label('3 · NUMBER PLATE'),
            TextField(
              controller: _plate,
              onChanged: (_) => setState(() {}),
              readOnly: !_manual,
              maxLength: 20,
              textCapitalization: TextCapitalization.characters,
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900, letterSpacing: 3),
              textAlign: TextAlign.center,
              decoration: InputDecoration(
                counterText: '',
                hintText: _manual ? 'Type the plate' : 'Filled by the scanner',
                suffixIcon: _manual ? null : const Icon(Icons.lock_rounded, color: Brand.muted, size: 20),
              ),
            ),
            if (_hint != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(children: [
                  Icon(_hintOk ? Icons.check_circle_rounded : Icons.info_rounded, size: 16, color: _hintOk ? Brand.accent : Brand.amber),
                  const SizedBox(width: 6),
                  Expanded(child: Text(_hint!, style: TextStyle(fontSize: 12, color: _hintOk ? Brand.accent : Brand.amber))),
                ]),
              ),
            if (_detected == null && !_manual) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => setState(() {
                  _manual = true;
                  _hint = 'Manual entry: type the plate exactly as on the vehicle. Your admin will see this flagged.';
                  _hintOk = false;
                }),
                icon: const Icon(Icons.edit_rounded),
                label: const Text('Scan failed - enter plate manually'),
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50), foregroundColor: Brand.amber, side: const BorderSide(color: Brand.amber), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
              ),
            ],
            const SizedBox(height: 6),
            Text(
              day
                  ? 'Day parking: one flat UGX 1,000 for any vehicle.'
                  : 'Billed per ${rates.blockHours} hours · ${rates.overstayHours % 1 == 0 ? rates.overstayHours.toInt() : rates.overstayHours}h late-pickup window before the next block · after 30 days billed per 24 hours',
              style: const TextStyle(color: Brand.muted, fontSize: 12),
            ),
            const SizedBox(height: 22),
            _label('PARKING TYPE'),
            Row(children: [
              Expanded(child: _parkingTile('standard', 'Standard', 'Per ${rates.blockHours}h', Icons.schedule_rounded)),
              const SizedBox(width: 10),
              Expanded(child: _parkingTile('day', 'Day parking', 'Flat UGX 1,000', Icons.wb_sunny_rounded)),
            ]),
            const SizedBox(height: 22),
            _label('PAYMENT AT CHECK-IN'),
            Row(children: [
              Expanded(child: _payTile(true, 'Paid', ugx(state.firstFee(_size, _parking, _plate.text)), Icons.check_circle_rounded, Brand.accent)),
              const SizedBox(width: 10),
              Expanded(child: _payTile(false, 'Not paid', 'Stays on Not Paid list', Icons.error_outline_rounded, Brand.danger)),
            ]),
            if (state.isMonthlyPlate(_plate.text))
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(children: [
                  const Icon(Icons.autorenew_rounded, size: 16, color: monthlyColor),
                  const SizedBox(width: 6),
                  Expanded(child: Text('Monthly car: billed ${ugx(monthlyNightRate)} per night.', style: const TextStyle(fontSize: 12, color: monthlyColor))),
                ]),
              ),
            if (isAdmin) ...[
            const SizedBox(height: 22),
            _label('ARRIVAL TIME (ADMIN)'),
            Container(
              decoration: BoxDecoration(color: Brand.surface, borderRadius: BorderRadius.circular(16)),
              child: Column(children: [
                SwitchListTile(
                  value: _backdate,
                  title: const Text('Already parked before today', style: TextStyle(fontWeight: FontWeight.w700)),
                  subtitle: const Text('Back-date vehicles that were in the lot before the app started', style: TextStyle(color: Brand.muted, fontSize: 12)),
                  onChanged: (v) {
                    setState(() {
                      _backdate = v;
                      if (!v) _entryAt = null;
                    });
                    if (v) _pickEntry();
                  },
                ),
                if (_backdate && _entryAt != null)
                  ListTile(
                    leading: const Icon(Icons.schedule_rounded, color: Brand.amber),
                    title: Text('Arrived ${timeText(_entryAt!)}', style: const TextStyle(fontWeight: FontWeight.w700)),
                    subtitle: const Text('Tap to change · flagged to your admin', style: TextStyle(color: Brand.muted, fontSize: 12)),
                    onTap: _pickEntry,
                  ),
              ]),
            ),
            ],
            const SizedBox(height: 22),
            _label('OWNER (OPTIONAL)'),
            TextField(controller: _name, textCapitalization: TextCapitalization.words, decoration: const InputDecoration(hintText: 'Owner name', prefixIcon: Icon(Icons.person_outline_rounded))),
            const SizedBox(height: 10),
            TextField(controller: _phone, keyboardType: TextInputType.phone, decoration: const InputDecoration(hintText: 'Phone number', prefixIcon: Icon(Icons.phone_outlined))),
          ],
          if (_err != null) Padding(padding: const EdgeInsets.only(top: 14), child: Text(_err!, style: const TextStyle(color: Brand.danger), textAlign: TextAlign.center)),
          if (_type != null && _bytes != null) ...[
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _busy ? null : _submit,
              icon: _busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5)) : const Icon(Icons.login_rounded),
              label: const Text('Log vehicle in'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _payTile(bool value, String title, String sub, IconData icon, Color color) {
    final sel = _paid == value;
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: () => setState(() => _paid = value),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 6),
        decoration: BoxDecoration(
          color: sel ? color.withValues(alpha: .12) : Brand.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: sel ? color : Colors.transparent, width: 1.5),
        ),
        child: Column(children: [
          Icon(icon, color: sel ? color : Brand.muted),
          const SizedBox(height: 4),
          Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
          Text(sub, style: const TextStyle(color: Brand.muted, fontSize: 11), textAlign: TextAlign.center),
        ]),
      ),
    );
  }

  Widget _parkingTile(String key, String title, String sub, IconData icon) {
    final sel = _parking == key;
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: () => setState(() => _parking = key),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          color: sel ? Brand.accent.withValues(alpha: .12) : Brand.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: sel ? Brand.accent : Colors.transparent, width: 1.5),
        ),
        child: Column(children: [
          Icon(icon, color: sel ? Brand.accent : Brand.muted),
          const SizedBox(height: 4),
          Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
          Text(sub, style: const TextStyle(color: Brand.muted, fontSize: 11)),
        ]),
      ),
    );
  }

  Widget _typeTile(String key, String label, IconData icon, String sub) {
    final sel = _type == key;
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: () => setState(() => _type = key),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 6),
        decoration: BoxDecoration(
          color: sel ? Brand.accent.withValues(alpha: .12) : Brand.surface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: sel ? Brand.accent : Colors.transparent, width: 1.5),
        ),
        child: Column(children: [
          Icon(icon, size: 34, color: sel ? Brand.accent : Brand.muted),
          const SizedBox(height: 8),
          Text(label, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
          const SizedBox(height: 2),
          Text(_parking == 'day' ? '$sub (day parking)' : '$sub / ${context.read<AppState>().lot!.rates.blockHours}h', style: const TextStyle(color: Brand.muted, fontSize: 11), textAlign: TextAlign.center),
        ]),
      ),
    );
  }
}
