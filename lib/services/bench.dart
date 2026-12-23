import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'app_source.dart';

/// Timings for tool/bench_android.sh, written to the log only when
/// `adb shell setprop debug.turbolaunch.bench 1` was run before the app
/// started. Off on every phone, where each call below returns at once.
class Bench {
  Bench._();

  static bool _on = false;

  /// Call once at start-up.
  static Future<void> init(AppSource source) async {
    _on = await source.benchMode();
    if (!_on) return;
    debugPrint('TurboLaunch bench: on');
    SchedulerBinding.instance.addTimingsCallback(_frames);
  }

  /// A keystroke in the search box: logs the time until the frame with its
  /// results is built, and the part of it spent building that frame
  /// (search, layout and paint on the UI thread). The rest is the wait for
  /// the screen's next refresh.
  static void keystroke() {
    if (!_on) return;
    final watch = Stopwatch()..start();
    var begin = 0;
    SchedulerBinding.instance.scheduleFrameCallback((_) => begin = watch.elapsedMicroseconds);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      final end = watch.elapsedMicroseconds;
      debugPrint('TurboLaunch bench keystroke: $end us, frame ${end - begin} us');
    });
  }

  /// From a tap or Enter to the platform call that starts the app returning.
  static Stopwatch? launchStarted() => _on ? (Stopwatch()..start()) : null;

  static void launchDone(Stopwatch? watch) {
    if (watch == null) return;
    debugPrint('TurboLaunch bench launch: ${watch.elapsedMicroseconds} us');
  }

  /// A refresh of the app list (after a package change, say), from its
  /// start to the frame with the new list, with how many listings it took.
  static Stopwatch? refreshStarted() => _on ? (Stopwatch()..start()) : null;

  static void refreshDone(Stopwatch? watch, int listings) {
    if (watch == null) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      debugPrint('TurboLaunch bench refresh: ${watch.elapsedMicroseconds} us, listings $listings');
    });
  }

  static void _frames(List<FrameTiming> timings) {
    for (final t in timings) {
      debugPrint(
        'TurboLaunch bench frame: build ${t.buildDuration.inMicroseconds} us, '
        'raster ${t.rasterDuration.inMicroseconds} us',
      );
    }
  }
}
