import 'package:flutter/material.dart';

import '../services/launch_log.dart';
import '../services/launcher_controller.dart';
import '../widgets/app_icon.dart';
import '../widgets/window_warning.dart';

/// Launch counts per app, most-launched first, with each app's home cell, so
/// the grid's order explains itself. Only the launches of the launch window
/// count; with sync, counts are every phone's.
class StatsScreen extends StatelessWidget {
  const StatsScreen({super.key, required this.controller, required this.icons});

  final LauncherController controller;
  final IconCache icons;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final stats = controller.stats;
        final total = stats.fold(0, (sum, s) => sum + s.launches);
        final here = stats.fold(0, (sum, s) => sum + s.here);
        final synced = controller.otherPhones.isNotEmpty;
        final rows = controller.rows;
        final window = describeWindow(controller.settings.launchWindowDays);
        return Scaffold(
          appBar: AppBar(title: const Text('Launch stats')),
          body: stats.isEmpty
              ? Center(
                  child: Text(
                    controller.settings.launchWindowDays == 0 ? 'Nothing launched yet' : 'Nothing launched in $window',
                  ),
                )
              // Built lazily: a phone may have launched hundreds of apps, and
              // each row loads an icon.
              : ListView.builder(
                  key: const Key('stats-list'),
                  itemCount: stats.length + 2,
                  itemBuilder: (context, i) {
                    if (i == 0) return WindowWarning(key: const Key('stats-window-warning'), controller: controller);
                    if (i == 1) {
                      return ListTile(
                        key: const Key('stats-total'),
                        title: Text(
                          synced ? '$total launches on all phones, $here here' : '$total launches on this phone',
                        ),
                        subtitle: Text(
                          'Counting ${window == 'all launches' ? 'all launches' : 'launches of $window'}. '
                          '${controller.settings.autoArrange ? 'The most launched app sits bottom right, the next ones to its left and above.' : 'Free home cells go to the most-launched apps; a placed app keeps its cell.'}',
                        ),
                      );
                    }
                    final s = stats[i - 2];
                    return ListTile(
                      key: ValueKey('stat-${s.app.key}'),
                      leading: AppIcon(app: s.app, cache: icons, size: 36),
                      title: Text(s.app.label),
                      // Rows count from the bottom, where the grid starts filling.
                      subtitle: Text(
                        [
                          s.inBar
                              ? 'In the quick bar'
                              : s.cell == null
                              ? 'Not on home'
                              : 'Home row ${rows - s.cell!.row}, column ${s.cell!.col + 1}',
                          if (synced) '${s.here} here',
                        ].join(', '),
                      ),
                      trailing: Text('${s.launches}', style: Theme.of(context).textTheme.titleMedium),
                    );
                  },
                ),
        );
      },
    );
  }
}
