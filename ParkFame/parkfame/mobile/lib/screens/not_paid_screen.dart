import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../app_state.dart';
import '../models.dart';
import '../theme.dart';
import '../utils.dart';
import '../widgets/plate_badge.dart';
import '../widgets/status_tag.dart';
import 'session_detail_screen.dart';

/// Every vehicle that still owes money, whether it is still parked or has already left.
/// A vehicle that was not paid at check-in stays here until the money is collected, so if it comes back
/// the attendant finds it (and the amount to ask for) here instead of searching the whole history.
class NotPaidScreen extends StatefulWidget {
  const NotPaidScreen({super.key});
  @override
  State<NotPaidScreen> createState() => _NotPaidScreenState();
}

class _NotPaidScreenState extends State<NotPaidScreen> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<AppState>();
    final q = normPlate(_search.text);
    final all = s.notPaid;
    final list = q.isEmpty ? all : all.where((x) => x.plate.contains(q)).toList();
    final owedAll = all.fold<num>(0, (a, x) => a + s.balanceOf(x));

    return SafeArea(
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Not Paid', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(q.isEmpty ? '${all.length} vehicles still owe money' : '${list.length} found for “$q”', style: const TextStyle(color: Brand.muted)),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                gradient: const LinearGradient(colors: [Color(0xFF3A1C2B), Color(0xFF1F1020)], begin: Alignment.topLeft, end: Alignment.bottomRight),
                border: Border.all(color: Brand.danger.withValues(alpha: .5)),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Owed so far', style: TextStyle(color: Color(0xFFD9A3B1), fontSize: 12)),
                const SizedBox(height: 2),
                Text(ugx(owedAll), style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: Brand.danger, letterSpacing: -.5)),
                const SizedBox(height: 6),
                const Text('Oldest first. Tap a vehicle to collect the money.', style: TextStyle(color: Color(0xFFD9A3B1), fontSize: 12)),
              ]),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              textCapitalization: TextCapitalization.characters,
              autocorrect: false,
              decoration: InputDecoration(
                hintText: 'Find a vehicle by plate…',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () {
                          _search.clear();
                          setState(() {});
                        },
                      ),
              ),
            ),
            const SizedBox(height: 12),
          ]),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: s.refresh,
            child: list.isEmpty
                ? ListView(physics: const AlwaysScrollableScrollPhysics(), padding: const EdgeInsets.fromLTRB(20, 0, 20, 40), children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 50),
                      child: Column(children: [
                        Icon(q.isEmpty ? Icons.verified_rounded : Icons.search_off_rounded, size: 60, color: Brand.muted.withValues(alpha: .6)),
                        const SizedBox(height: 10),
                        Text(q.isEmpty ? 'Everyone has paid.' : 'No unpaid vehicle matches “$q”.', style: const TextStyle(color: Brand.muted)),
                      ]),
                    ),
                  ])
                : ListView.builder(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 40),
                    itemCount: list.length,
                    itemBuilder: (context, i) => _NotPaidTile(list[i], s.balanceOf(list[i])),
                  ),
          ),
        ),
      ]),
    );
  }
}

class _NotPaidTile extends StatelessWidget {
  final ParkSession x;
  final num owed;
  const _NotPaidTile(this.x, this.owed);

  @override
  Widget build(BuildContext context) {
    final st = context.read<AppState>();
    final times = st.timesNotPaid(x.plate);
    final left = x.status == 'exited' && x.exitAt != null;
    final mins = left ? (x.minutes ?? x.exitAt!.difference(x.entryAt).inMinutes) : DateTime.now().difference(x.entryAt).inMinutes;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: Brand.surface,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SessionDetailScreen(session: x))),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(color: Brand.surface2, borderRadius: BorderRadius.circular(14)),
                child: Icon(sizeIcon(x.size), color: Brand.danger),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    PlateBadge(x.plate, size: 15),
                    SessionTag(x),
                  ]),
                  const SizedBox(height: 8),
                  Text('${x.sizeLabel} · in ${timeText(x.entryAt)}', style: const TextStyle(color: Brand.muted, fontSize: 12)),
                  if (times > 1) ...[
                    const SizedBox(height: 2),
                    Text('Not paid $times times · total ${ugx(st.owedByPlate(x.plate))}', style: const TextStyle(color: Brand.danger, fontSize: 12, fontWeight: FontWeight.w800)),
                  ],
                  if (left) ...[
                    const SizedBox(height: 2),
                    Text('Left ${timeText(x.exitAt!)}', style: const TextStyle(color: Brand.amber, fontSize: 12, fontWeight: FontWeight.w600)),
                  ],
                  if (x.ownerName != null && x.ownerName!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text('${x.ownerName}${x.ownerPhone != null && x.ownerPhone!.isNotEmpty ? ' · ${x.ownerPhone}' : ''}', style: const TextStyle(color: Brand.muted, fontSize: 12)),
                  ],
                ]),
              ),
              const SizedBox(width: 10),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(ugx(owed), style: const TextStyle(fontWeight: FontWeight.w900, color: Brand.danger)),
                if (x.paidAmount > 0) Text('paid ${ugx(x.paidAmount)}', style: const TextStyle(color: Brand.muted, fontSize: 11)),
                const SizedBox(height: 6),
                Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.timer_outlined, size: 14, color: Brand.muted),
                  const SizedBox(width: 4),
                  Text(durationText(mins), style: const TextStyle(color: Brand.muted, fontSize: 12, fontWeight: FontWeight.w600)),
                ]),
                if (x.pending) ...[
                  const SizedBox(height: 4),
                  const Icon(Icons.cloud_upload_outlined, color: Brand.amber, size: 18),
                ],
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}
