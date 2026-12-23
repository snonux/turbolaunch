import 'dart:async';
import 'dart:typed_data';

import 'package:launcher_platform/launcher_platform.dart';

import 'app_pairs.dart';

/// One launchable app, or a saved app pair. [key] is
/// `package/activity#userSerial` (or `pair:<first>|<second>`) and stays
/// stable, so launch counts and home slots are stored under it.
class AppEntry {
  const AppEntry({required this.key, required this.label, this.otherProfile = false, this.paused = false})
    : pair = null;

  AppEntry.pair(AppPair this.pair) : key = pair.key, label = pair.name, otherProfile = false, paused = false;

  final String key;
  final String label;

  /// In a work profile or another profile than the launcher's own.
  final bool otherProfile;

  /// Its profile is paused (work apps off); starting it asks to resume.
  final bool paused;

  /// Set for an app pair, which opens two apps in split screen.
  final AppPair? pair;

  bool get isPair => pair != null;

  /// The Android package; empty for a pair.
  String get packageName => isPair ? '' : key.substring(0, key.indexOf('/'));

  @override
  bool operator ==(Object other) =>
      other is AppEntry &&
      other.key == key &&
      other.label == label &&
      other.otherProfile == otherProfile &&
      other.paused == paused;

  @override
  int get hashCode => Object.hash(key, label, otherProfile, paused);

  @override
  String toString() => 'AppEntry($label, $key)';
}

/// One long-press shortcut of an app, searchable like an app.
class ShortcutEntry {
  const ShortcutEntry({required this.packageName, required this.id, required this.userSerial, required this.label});

  final String packageName;
  final String id;
  final int userSerial;
  final String label;

  /// Whether [app] is the app this shortcut belongs to.
  bool belongsTo(AppEntry app) => app.packageName == packageName && app.key.endsWith('#$userSerial');

  @override
  bool operator ==(Object other) =>
      other is ShortcutEntry && other.packageName == packageName && other.id == id && other.userSerial == userSerial;

  @override
  int get hashCode => Object.hash(packageName, id, userSerial);
}

/// What [AppSource.events] reports.
enum AppSourceEvent {
  /// Apps were installed, removed or updated: list them again.
  packagesChanged,

  /// Home was pressed while the launcher was already in front.
  homePressed,

  /// Home was pressed in another app, which brings the launcher back.
  homeReturned,
}

/// Everything the UI needs from the device. [PlatformAppSource] talks to
/// Android; [FakeAppSource] serves the tests.
abstract class AppSource {
  Stream<AppSourceEvent> get events;

  /// With each [AppSourceEvent.packagesChanged]: the packages that changed,
  /// or null when any may have (a work profile paused, say).
  Stream<Set<String>?> get changedPackages;
  Future<List<AppEntry>> listApps();
  Future<Uint8List?> icon(AppEntry app);
  Future<bool> launch(AppEntry app);
  Future<bool> appInfo(AppEntry app);

  /// Milliseconds from process start to now, or -1 where unknown.
  Future<int> startupMillis();

  /// Whether to log benchmark timings (tool/bench_android.sh turns it on).
  Future<bool> benchMode();
  Future<bool> splitServiceEnabled();

  /// Locks the phone; false when the accessibility service is off.
  Future<bool> lockScreen();

  /// Pulls down the notification shade; false when Android refused.
  Future<bool> expandNotifications();

  /// Pulls down the quick settings panel; false when Android refused.
  Future<bool> expandQuickSettings();

  /// One of the accessibility service's global actions: `recents`,
  /// `powerMenu`, `screenshot` or `splitScreen`. False when the service is off.
  Future<bool> globalAction(String name);

  /// Turns the flashlight on or off; false when there is none.
  Future<bool> toggleFlashlight();

  /// Saves [content] where the user picks; the file's name, or null when cancelled.
  Future<String?> saveTextFile(String name, String content);

  /// The text of a file the user picks, or null when cancelled.
  Future<String?> openTextFile();
  Future<void> openAccessibilitySettings();
  Future<void> openHomeSettings();
  Future<PairOutcome> launchPair(AppEntry first, AppEntry second);

  /// Battery level in percent, or -1 where unknown.
  Future<int> battery();
  Future<bool> uninstall(AppEntry app);

  /// Whether each of [apps] is a system app and when it was installed, by
  /// key; apps the device does not know are left out.
  Future<Map<String, PlatformAppDetails>> appDetails(List<AppEntry> apps);
  Future<List<ShortcutEntry>> shortcuts();
  Future<bool> startShortcut(ShortcutEntry shortcut);

  /// True when set, false on failure, null when the user cancelled.
  Future<bool?> pickWallpaper(WallpaperTarget target);
}

class PlatformAppSource implements AppSource {
  PlatformAppSource([this._platform = const LauncherPlatform()]);

  final LauncherPlatform _platform;

  /// The platform's events, listened to once: an event channel has one
  /// sink on the Android side, so a second listener would take every event
  /// from the first (Home presses included).
  late final Stream<String> _raw = _platform.events.asBroadcastStream();

  @override
  late final Stream<AppSourceEvent> events = _raw.map(
    (e) => switch (e) {
      'home' => AppSourceEvent.homePressed,
      'homeReturn' => AppSourceEvent.homeReturned,
      _ => AppSourceEvent.packagesChanged,
    },
  );

  @override
  late final Stream<Set<String>?> changedPackages = _raw
      .where((e) => e == 'packages' || e.startsWith('packages:'))
      .map((e) => e == 'packages' ? null : e.substring(9).split(',').toSet());

  @override
  Future<List<AppEntry>> listApps() async => [
    for (final a in await _platform.listApps())
      AppEntry(key: a.key, label: a.label, otherProfile: a.otherProfile, paused: a.paused),
  ];

  @override
  Future<Uint8List?> icon(AppEntry app) => _platform.icon(app.key);

  @override
  Future<bool> launch(AppEntry app) => _platform.launch(app.key);

  @override
  Future<bool> appInfo(AppEntry app) => _platform.appInfo(app.key);

  @override
  Future<int> startupMillis() => _platform.startupMillis();

  @override
  Future<bool> benchMode() => _platform.benchMode();

  @override
  Future<bool> splitServiceEnabled() => _platform.splitServiceEnabled();

  @override
  Future<bool> lockScreen() => _platform.lockScreen();

  @override
  Future<bool> expandNotifications() => _platform.expandNotifications();

  @override
  Future<bool> expandQuickSettings() => _platform.expandQuickSettings();

  @override
  Future<bool> globalAction(String name) => _platform.globalAction(name);

  @override
  Future<bool> toggleFlashlight() => _platform.toggleFlashlight();

  @override
  Future<String?> saveTextFile(String name, String content) => _platform.saveTextFile(name, content);

  @override
  Future<String?> openTextFile() => _platform.openTextFile();

  @override
  Future<void> openAccessibilitySettings() => _platform.openAccessibilitySettings();

  @override
  Future<void> openHomeSettings() => _platform.openHomeSettings();

  @override
  Future<PairOutcome> launchPair(AppEntry first, AppEntry second) => _platform.launchPair(first.key, second.key);

  @override
  Future<int> battery() => _platform.battery();

  @override
  Future<bool> uninstall(AppEntry app) => _platform.uninstall(app.key);

  @override
  Future<Map<String, PlatformAppDetails>> appDetails(List<AppEntry> apps) =>
      _platform.appDetails([for (final a in apps) a.key]);

  @override
  Future<List<ShortcutEntry>> shortcuts() async => [
    for (final s in await _platform.shortcuts())
      ShortcutEntry(packageName: s.packageName, id: s.id, userSerial: s.userSerial, label: s.label),
  ];

  @override
  Future<bool> startShortcut(ShortcutEntry s) => _platform.startShortcut(
    PlatformShortcut(packageName: s.packageName, id: s.id, userSerial: s.userSerial, label: s.label),
  );

  @override
  Future<bool?> pickWallpaper(WallpaperTarget target) => _platform.pickWallpaper(target);
}

/// An in-memory device: a fixed app list, and a record of what was launched.
class FakeAppSource implements AppSource {
  FakeAppSource(List<AppEntry> apps, {List<ShortcutEntry> shortcuts = const []})
    : _apps = List.of(apps),
      _shortcuts = List.of(shortcuts);

  List<AppEntry> _apps;
  final List<ShortcutEntry> _shortcuts;
  final launched = <AppEntry>[];
  final shortcutsStarted = <ShortcutEntry>[];
  final uninstalled = <AppEntry>[];
  final wallpapers = <WallpaperTarget>[];
  final pairs = <(AppEntry, AppEntry)>[];
  int locks = 0;
  int shades = 0;
  int quickSettings = 0;
  final globalActions = <String>[];
  bool flashlight = false;

  /// Files "saved" through [saveTextFile], by name; [openTextFile] returns [fileToOpen].
  final savedFiles = <String, String>{};
  String? fileToOpen;
  final _events = StreamController<AppSourceEvent>.broadcast();
  final _changed = StreamController<Set<String>?>.broadcast();
  bool serviceEnabled = false;

  /// Replaces the app list, as installing or removing apps does; [changed]
  /// names the packages that changed (null: any may have).
  void setApps(List<AppEntry> apps, {Set<String>? changed}) {
    _apps = List.of(apps);
    _changed.add(changed);
    _events.add(AppSourceEvent.packagesChanged);
  }

  set apps(List<AppEntry> apps) => setApps(apps);

  /// How many times [listApps] was called.
  int listCalls = 0;

  void pressHome() => _events.add(AppSourceEvent.homePressed);

  /// Home pressed in another app, which brings the launcher back.
  void returnHome() => _events.add(AppSourceEvent.homeReturned);

  @override
  Stream<AppSourceEvent> get events => _events.stream;

  @override
  Stream<Set<String>?> get changedPackages => _changed.stream;

  @override
  Future<List<AppEntry>> listApps() async {
    listCalls++;
    return List.of(_apps);
  }

  /// Icons by app key, for [icon]; none by default.
  final iconBytes = <String, Uint8List>{};

  /// How many times [icon] was called.
  int iconCalls = 0;

  @override
  Future<Uint8List?> icon(AppEntry app) async {
    iconCalls++;
    return iconBytes[app.key];
  }

  @override
  Future<bool> launch(AppEntry app) async {
    launched.add(app);
    return true;
  }

  @override
  Future<bool> appInfo(AppEntry app) async => true;

  @override
  Future<int> startupMillis() async => -1;

  @override
  Future<bool> benchMode() async => false;

  @override
  Future<bool> splitServiceEnabled() async => serviceEnabled;

  @override
  Future<bool> lockScreen() async {
    if (!serviceEnabled) return false;
    locks++;
    return true;
  }

  @override
  Future<bool> expandNotifications() async {
    shades++;
    return true;
  }

  @override
  Future<bool> expandQuickSettings() async {
    quickSettings++;
    return true;
  }

  @override
  Future<bool> globalAction(String name) async {
    if (!serviceEnabled) return false;
    globalActions.add(name);
    return true;
  }

  @override
  Future<bool> toggleFlashlight() async {
    flashlight = !flashlight;
    return true;
  }

  @override
  Future<String?> saveTextFile(String name, String content) async {
    savedFiles[name] = content;
    // An import opens what the last export saved.
    fileToOpen = content;
    return name;
  }

  @override
  Future<String?> openTextFile() async => fileToOpen;

  @override
  Future<void> openAccessibilitySettings() async {}

  @override
  Future<void> openHomeSettings() async {}

  @override
  Future<PairOutcome> launchPair(AppEntry first, AppEntry second) async {
    pairs.add((first, second));
    return serviceEnabled ? PairOutcome.split : PairOutcome.noService;
  }

  int batteryCalls = 0;

  @override
  Future<int> battery() async {
    batteryCalls++;
    return 87;
  }

  @override
  Future<bool> uninstall(AppEntry app) async {
    uninstalled.add(app);
    return true;
  }

  /// What [appDetails] reports, by key; apps not in it are not system apps,
  /// installed at the epoch.
  final details = <String, PlatformAppDetails>{};

  @override
  Future<Map<String, PlatformAppDetails>> appDetails(List<AppEntry> apps) async => {
    for (final a in apps)
      if (_apps.contains(a)) a.key: details[a.key] ?? PlatformAppDetails(system: false, installed: DateTime.utc(1970)),
  };

  @override
  Future<List<ShortcutEntry>> shortcuts() async => List.of(_shortcuts);

  @override
  Future<bool> startShortcut(ShortcutEntry shortcut) async {
    shortcutsStarted.add(shortcut);
    return true;
  }

  @override
  Future<bool?> pickWallpaper(WallpaperTarget target) async {
    wallpapers.add(target);
    return true;
  }
}
