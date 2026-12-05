import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../app_state.dart';
import '../models.dart';
import '../theme.dart';

const monthlyColor = Color(0xFF7C9CFF);

/// A small coloured label such as PAID, NOT PAID or MONTHLY.
class StatusTag extends StatelessWidget {
  final String label;
  final Color color;
  final IconData? icon;
  const StatusTag(this.label, this.color, {super.key, this.icon});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .16),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (icon != null) ...[Icon(icon, size: 12, color: color), const SizedBox(width: 4)],
        Text(label, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: .4)),
      ]),
    );
  }
}

/// The tags for a vehicle: MONTHLY (if it is a monthly car) plus its payment status:
/// PAID (nothing owed), BALANCE DUE (paid at check-in but more is owed now) or NOT PAID.
class SessionTag extends StatelessWidget {
  final ParkSession s;
  const SessionTag(this.s, {super.key});

  @override
  Widget build(BuildContext context) {
    final st = context.read<AppState>();
    final owed = st.balanceOf(s);
    final times = st.timesNotPaid(s.plate); // how many times this vehicle has not paid (records still owing)
    final x = times > 0 ? ' ×$times' : '';
    return Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
      if (s.monthly) const StatusTag('MONTHLY', monthlyColor, icon: Icons.autorenew_rounded),
      if (owed <= 0)
        const StatusTag('PAID', Brand.accent, icon: Icons.check_circle_rounded)
      else if (s.paidAmount > 0)
        StatusTag('BALANCE DUE$x', Brand.amber, icon: Icons.hourglass_bottom_rounded)
      else
        StatusTag('NOT PAID$x', Brand.danger, icon: Icons.error_outline_rounded),
    ]);
  }
}
