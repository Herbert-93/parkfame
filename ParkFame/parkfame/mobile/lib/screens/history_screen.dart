import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../app_state.dart';
import '../models.dart';
import '../theme.dart';
import '../utils.dart';
import '../widgets/plate_badge.dart';
import '../widgets/status_tag.dart';
import 'session_detail_screen.dart';

class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});
  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  final _search = TextEditingController();
  Timer? _debounce;
  int _seq = 0;
  bool _searching = false;
  List<ParkSession> _remote = []; // matches found on the server (older records the phone does not hold)

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onChanged(String _) {
    setState(() {});
    _debounce?.cancel();
    final q = normPlate(_search.text);
    if (q.length < 2) {
      _seq++;
      setState(() {
        _remote = [];
        _searching = false;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 450), () => _searchServer(q));
  }

  /// The phone only keeps the latest records, so a search also asks the server for older ones.
  Future<void> _searchServer(String q) async {
    if (!mounted) return;
    final st = context.read<AppState>();
    final seq = ++_seq;
    setState(() => _searching = true);
    try {
      final r = await st.api.sessions('exited', lotId: st.lot?.id, search: q);
      if (!mounted || seq != _seq) return;
      setState(() {
        _remote = r;
        _searching = false;
      });
    } catch (_) {
      if (mounted && seq == _seq) setState(() => _searching = false); // offline: the saved records are still searched
    }
  }

  List<ParkSession> _results(List<ParkSession> all, String q) {
    if (q.isEmpty) return all;
    final local = all.where((x) => x.plate.contains(q)).toList();
    final ids = {for (final x in local) x.id};
    final extra = _remote.where((x) => x.plate.contains(q) && !ids.contains(x.id));
    return [...local, ...extra]..sort((a, b) => (b.exitAt ?? b.entryAt).compareTo(a.exitAt ?? a.entryAt));
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<AppState>();
    final q = normPlate(_search.text);
    final all = s.history;
    final list = _results(all, q);

    return SafeArea(
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('History', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(q.isEmpty ? '${all.length} vehicles that have left' : '${list.length} found for “$q”', style: const TextStyle(color: Brand.muted)),
            const SizedBox(height: 14),
            TextField(
              controller: _search,
              onChanged: _onChanged,
              textCapitalization: TextCapitalization.characters,
              autocorrect: false,
              decoration: InputDecoration(
                hintText: 'Search any car or bike by plate…',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _searching
                    ? const Padding(padding: EdgeInsets.all(14), child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)))
                    : (_search.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () {
                              _search.clear();
                              _onChanged('');
                            },
                          )),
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
                      padding: const EdgeInsets.symmetric(vertical: 60),
                      child: Center(child: Text(q.isEmpty ? 'Nothing here yet.' : 'No record matches “$q”.', style: const TextStyle(color: Brand.muted))),
                    ),
                  ])
                : ListView.builder(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 40),
                    itemCount: list.length,
                    itemBuilder: (context, i) => _HistoryTile(list[i]),
                  ),
          ),
        ),
      ]),
    );
  }
}

class _HistoryTile extends StatelessWidget {
  final ParkSession x;
  const _HistoryTile(this.x);

  @override
  Widget build(BuildContext context) {
    final owed = context.read<AppState>().balanceOf(x);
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
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    PlateBadge(x.plate, size: 14),
                    SessionTag(x),
                  ]),
                  const SizedBox(height: 8),
                  Text(x.sizeLabel, style: const TextStyle(color: Brand.muted, fontSize: 12)),
                  const SizedBox(height: 2),
                  Text('In:  ${timeText(x.entryAt)}', style: const TextStyle(color: Brand.muted, fontSize: 12)),
                  const SizedBox(height: 2),
                  Text('Out: ${x.exitAt == null ? '-' : timeText(x.exitAt!)}', style: const TextStyle(color: Brand.muted, fontSize: 12)),
                ]),
              ),
              const SizedBox(width: 10),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                if (owed > 0)
                  Text('Owes ${ugx(owed)}', style: const TextStyle(fontWeight: FontWeight.w900, color: Brand.danger))
                else
                  Text('Paid ${ugx(x.paidAmount)}', style: const TextStyle(fontWeight: FontWeight.w900, color: Brand.accent)),
                const SizedBox(height: 6),
                Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.timer_outlined, size: 14, color: Brand.muted),
                  const SizedBox(width: 4),
                  Text(durationText(x.minutes ?? 0), style: const TextStyle(color: Brand.muted, fontSize: 12, fontWeight: FontWeight.w600)),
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
