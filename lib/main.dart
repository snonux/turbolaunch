import 'package:flutter/material.dart';

import 'screens/home_screen.dart';
import 'services/app_source.dart';
import 'services/launcher_controller.dart';
import 'services/bench.dart';
import 'services/launcher_store.dart';
import 'services/startup_timer.dart';
import 'widgets/app_icon.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final AppSource source = PlatformAppSource();
  // The device lists the apps while the settings load, not after.
  final apps = source.listApps();
  final store = await LauncherStore.open();
  runApp(TurboLaunchApp(source: source, store: store, apps: apps));
  StartupTimer.measureAfterFirstFrame(source);
  Bench.init(source);
}

class TurboLaunchApp extends StatefulWidget {
  const TurboLaunchApp({super.key, required this.source, required this.store, this.apps});

  final AppSource source;
  final LauncherStore store;

  /// A listing of the apps already under way at start-up.
  final Future<List<AppEntry>>? apps;

  @override
  State<TurboLaunchApp> createState() => _TurboLaunchAppState();
}

class _TurboLaunchAppState extends State<TurboLaunchApp> {
  late final controller = LauncherController(widget.source, widget.store);
  late final icons = IconCache(widget.source);

  @override
  void initState() {
    super.initState();
    StartupTimer.measureHomeReady(widget.source, controller);
    widget.source.changedPackages.listen(icons.stale);
    controller.refresh(apps: widget.apps);
  }

  @override
  void dispose() {
    controller.dispose();
    icons.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness b) => ThemeData(brightness: b, colorSchemeSeed: Colors.grey, useMaterial3: true);
    return MaterialApp(
      title: 'TurboLaunch',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      home: HomeScreen(controller: controller, icons: icons),
    );
  }
}
