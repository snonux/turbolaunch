import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:launcher_platform/launcher_platform.dart';

import 'app_pairs.dart';
import 'app_source.dart';
import 'bench.dart';
import 'fuzzy.dart';
import 'home_grid.dart';
import 'launch_log.dart';
import 'launcher_store.dart';
import 's3_config.dart';
import 's3_object_client.dart';
import 'settings_backup.dart';
import 'sync.dart';

/// One line in the search results: an app, or one of an app's shortcuts.
class SearchResult {
  const SearchResult.app(AppEntry this.app, {this.positions = const []}) : shortcut = null, owner = app;

  const SearchResult.shortcut(ShortcutEntry this.shortcut, this.owner, {this.positions = const []}) : app = null;

  final AppEntry? app;
  final ShortcutEntry? shortcut;

  /// The app itself, or the app the shortcut belongs to.
  final AppEntry? owner;

  /// Matched character positions in [title], for highlighting.
  final List<int> positions;

  String get title => app?.label ?? shortcut!.label;
}

/// One line of the stats screen: launches on every phone, and on this one.
typedef AppStat = ({AppEntry app, int launches, int here, Cell? cell, bool inBar});

/// One line of the rarely used apps screen: launches on this phone, and with
/// sync on every phone.
typedef RareApp = ({AppEntry app, int here, int launches});

/// One app in the quick launch bar: [app] when it is installed here, else
/// the name of the app another phone put there, drawn as a ghost.
typedef QuickBarItem = ({String key, AppEntry? app, String label});

/// Why "Sync now" failed; [message] is shown as is.
class SyncException implements Exception {
  const SyncException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The launcher's state: apps, app pairs, shortcuts, launch counts, the home
/// grid, the search query, settings and the S3 sync. Persists through
/// [LauncherStore].
class LauncherController extends ChangeNotifier {
  LauncherController(
    this.source,
    this.store, {
    S3ObjectClient Function(S3Config)? s3Client,
    DateTime Function()? clock,
    this.syncPrefix = kSyncPrefix,
  }) : _s3Client = s3Client ?? MinioS3ObjectClient.new,
       _clock = clock ?? DateTime.now {
    _load();
    _subscription = source.events.listen(_onEvent);
  }

  void _load() {
    _pairs = store.pairs;
    // The app list from the last run, so a cold start shows the home grid at
    // once; [refresh] replaces it with the device's current list.
    final snapshot = _loaded ? const <AppEntry>[] : store.appSnapshot;
    if (snapshot.isNotEmpty) {
      _setInstalled(snapshot);
      _loaded = true;
    }
    _slots = store.slots;
    _excluded = store.excluded;
    _hidden = store.hidden;
    _bar = store.quickBar;
    _barChanged = store.quickBarChanged;
    _settings = store.settings;
    _quickHide = store.quickHide;
    _sync = store.syncConfig;
    _remote = store.remote;
    // Counts from before launch days were kept count as made today, so they
    // age out of the window rather than vanish at once.
    var days = store.launchDays;
    if (days == null) {
      days = daysFromCounts(store.legacyCounts, launchDay(_clock()));
      store.setLaunchDays(days);
    }
    _days = days;
    _windowFrom = null;
    _applyWindow();
    // Cells lent out before ghost icons go back to the app they were kept
    // for: the borrower is placed again, in a ghost's cell only when no
    // other cell is free.
    final legacy = store.legacyLent;
    if (legacy.isNotEmpty) {
      _slots = {..._slots}..removeWhere((cell, _) => legacy.containsKey(cell));
      store.setSlots(_slots);
      store.clearLegacyLent();
    }
    _lent = store.lent;
    _ghosts = store.ghosts;
    _layoutSize = store.layoutSize;
    _layouts = {
      for (final e in store.layouts.entries) e.key: (slots: e.value.slots, lent: e.value.lent, ghosts: e.value.ghosts),
    };
    _lastSync = store.lastSync;
    _lastAttempt = store.lastSyncAttempt;
    _syncSince = store.syncSince;
    // Sync switched on before the warning existed: the week starts now.
    if (_sync.enabled && _syncSince == null) {
      _syncSince = _clock();
      store.setSyncSince(_syncSince!);
    }
    _totals = null;
  }

  final AppSource source;
  final LauncherStore store;
  late final StreamSubscription<AppSourceEvent> _subscription;
  final S3ObjectClient Function(S3Config) _s3Client;
  final DateTime Function() _clock;

  /// Where the phones' files live in the bucket.
  final String syncPrefix;

  /// Installed apps, alphabetical.
  List<AppEntry> _installed = const [];

  /// The apps in the order the device (or the snapshot) last listed them.
  List<AppEntry>? _listed;

  /// [_installed] plus the app pairs whose two apps are both installed.
  List<AppEntry> _apps = const [];
  late List<AppPair> _pairs;
  List<ShortcutEntry> _shortcuts = const [];

  /// The app each shortcut belongs to, by package and user serial.
  Map<(String, int), AppEntry> _owners = const {};

  /// [_apps] and [_installed] by key, so a lookup never walks the list.
  Map<String, AppEntry> _byKey = const {};
  Map<String, AppEntry> _installedByKey = const {};

  /// Labels folded for search once, not on every keystroke.
  final _folded = <String, String>{};
  String _fold(String label) => _folded.putIfAbsent(label, () => foldForSearch(label));

  /// This phone's launches per app and day, and per app within the window.
  late LaunchDays _days;
  Map<String, int> _counts = const {};

  /// The first day of the launch window [_counts] were counted for.
  String? _windowFrom;
  late Map<Cell, String> _slots;
  late Set<String> _excluded;
  late Set<String> _hidden;

  /// The quick launch bar, left to right (see [LauncherStore.quickBar]), and
  /// when it last changed. A bar synced from another phone may hold apps
  /// hidden here; read it through [_unhidden], which leaves them out.
  late List<String> _bar;
  DateTime? _barChanged;
  late LauncherSettings _settings;
  late bool _quickHide;
  late SyncConfig _sync;

  /// The other phones' files from the last sync, and their counts added up.
  late List<DeviceSync> _remote;
  Map<String, int> _remoteCounts = const {};

  /// Cells kept for an app this phone lacks, by its sync key.
  Map<Cell, String> _ghosts = const {};

  /// Ghost cells a local app borrowed because no other cell was free, by the
  /// sync key of the app they are kept for.
  late Map<Cell, String> _lent;
  DateTime? _lastSync;
  DateTime? _lastAttempt;
  DateTime? _syncSince;
  Future<void>? _syncing;

  /// Sync keys of the installed apps and pairs, and back.
  Map<String, String> _syncKeys = const {};
  Map<String, String> _localKeys = const {};

  /// This phone's counts plus the other phones', by app key.
  Map<String, int>? _totals;

  /// Whether the home screen is in front; see [setInFront].
  bool _inFront = false;

  /// Whether it has been in front since the start, so a start is not taken
  /// for someone coming back to it.
  bool _seenInFront = false;

  /// An arrangement by launches waits for the home screen to be left.
  bool _arrangePending = false;

  /// The next placement arranges by launches even with the home in front.
  bool _arrangeNow = false;

  /// The last grid height seen, kept while settings reset [_rows].
  int _lastRows = 0;
  String _query = '';
  bool _loaded = false;
  int _rows = 0, _cols = 0;

  /// The grid size [_slots] is for, `rowsxcols`, and the cells of the other
  /// sizes the grid had. Rotating the screen changes the size; turning it
  /// back brings back the cells of that size as they were.
  String? _layoutSize;
  late Map<String, ({Map<Cell, String> slots, Map<Cell, String> lent, Map<Cell, String> ghosts})> _layouts;

  /// Bumped on every Home press, so the UI can drop focus and the keyboard.
  int homePresses = 0;

  /// Whether the last Home press came from another app, not the home screen.
  bool homeFromApp = false;

  /// Apps and app pairs, alphabetical.
  List<AppEntry> get apps => _apps;

  /// Installed apps without the pairs, for picking a pair's apps.
  List<AppEntry> get installedApps => _installed;
  List<AppPair> get pairs => List.unmodifiable(_pairs);

  /// Every app's shortcuts, for picking one for a gesture.
  List<ShortcutEntry> get shortcuts => _shortcuts;

  /// The app [s] belongs to, if it is installed.
  AppEntry? shortcutOwner(ShortcutEntry s) => _owners[(s.packageName, s.userSerial)];

  /// The app or app pair with [key], if both its apps are installed.
  AppEntry? entryByKey(String key) => _byKey[key];
  String get query => _query;
  bool get loaded => _loaded;

  /// Launches on this phone within the launch window.
  Map<String, int> get counts {
    _applyWindow();
    return Map.unmodifiable(_counts);
  }

  /// Launches within the launch window on this phone and, with sync, on the
  /// other phones.
  Map<String, int> get totals {
    _applyWindow();
    return _totals ??= _sumCounts();
  }

  /// Counts only the launches from the first day of the window on, for this
  /// phone and the others, and purges this phone's older days. It runs
  /// whenever the counts are read, so the window moves on with the date.
  void _applyWindow({bool force = false}) {
    final start = windowStart(_clock(), _settings.launchWindowDays);
    if (!force && start == _windowFrom) return;
    _windowFrom = start;
    final kept = purgeBefore(_days, start);
    if (!identical(kept, _days)) {
      _days = kept;
      store.setLaunchDays(_days);
    }
    _counts = windowCounts(_days, start);
    _remoteCounts = remoteCounts(_remote, start: start);
    _totals = null;
  }

  /// The other phones that count launches over another window than this
  /// one, so their counts weigh differently in the sums.
  List<DeviceSync> get windowMismatches => otherWindows(_remote, _settings.launchWindowDays);

  /// The launches of phone [d] that count here, within this phone's window.
  int launchesOn(DeviceSync d) {
    _applyWindow();
    return d.countsSince(_windowFrom ?? '').values.fold(0, (sum, n) => sum + n);
  }

  Map<String, int> _sumCounts() {
    if (_remoteCounts.isEmpty) return _counts;
    final sum = Map.of(_counts);
    for (final e in _syncKeys.entries) {
      final remote = _remoteCounts[e.value];
      if (remote != null) sum[e.key] = (sum[e.key] ?? 0) + remote;
    }
    return sum;
  }

  SyncConfig get syncConfig => _sync;
  DateTime? get lastSync => _lastSync;

  /// The other phones, as the last sync found them.
  List<DeviceSync> get otherPhones => List.unmodifiable(_remote);
  Set<String> get hidden => Set.unmodifiable(_hidden);
  LauncherSettings get settings => _settings;
  bool get quickHide => _quickHide;
  int get rows => _rows;
  int get cols => _cols;

  bool isHidden(AppEntry a) => _hidden.contains(a.key);

  /// The quick launch bar's apps, left to right, ghosts included and apps
  /// hidden on this phone left out.
  List<QuickBarItem> get quickBar {
    final inputs = [_bar, _hidden, _byKey, _localKeys, _remote];
    final cached = _quickBarMemo;
    if (cached != null && _same(cached.$1, inputs)) return cached.$2;
    final items = List<QuickBarItem>.unmodifiable([
      for (final key in _unhidden(_bar))
        if (_byKey[_barLocal(key)] case final app?)
          (key: key, app: app, label: app.label)
        else
          (key: key, app: null, label: _ghostLabel(_syncKeyOf(key))),
    ]);
    _quickBarMemo = (inputs, items);
    return items;
  }

  (List<Object>, List<QuickBarItem>)? _quickBarMemo;

  /// Whether the memo inputs [a] and [b] are the same objects: the state
  /// they come from is replaced, never changed in place, so identity is
  /// enough to know a getter's last answer still holds.
  static bool _same(List<Object> a, List<Object> b) {
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  /// The name of the app another phone has with [syncKey]; the busiest
  /// phone's labels are merged once per sync, not looked up per ghost.
  String _ghostLabel(String syncKey) {
    if (!identical(_labelsFor, _remote)) {
      _labelsFor = _remote;
      _labels = ghostLabels(_remote);
    }
    return _labels(syncKey);
  }

  List<DeviceSync>? _labelsFor;
  String Function(String) _labels = (key) => key;

  /// The app key of a bar entry: a missing app's sync key turns into the app
  /// key once the app is installed.
  String _barLocal(String key) => _localKeys[key] ?? key;

  /// The entries of [bar] whose app is not hidden on this phone. A synced bar
  /// is shared but hiding is per phone, so a newer bar from another phone may
  /// bring back an app [setHidden] took out. Its entry stays in [_bar] and is
  /// only left out wherever this phone reads the bar: that way this phone's
  /// own changes do not take the app out of the other phones' bars, and
  /// unhiding it shows it again.
  List<String> _unhidden(List<String> bar) => [
    for (final k in bar)
      if (!_hidden.contains(_barLocal(k))) k,
  ];

  /// Where in [bar] an entry goes to show in slot [at] (null: after the last).
  /// Hidden apps have no slot, so the two differ once [bar] holds one.
  int _barIndex(List<String> bar, int? at) {
    final shown = _unhidden(bar);
    final slot = (at ?? shown.length).clamp(0, shown.length);
    return slot < shown.length ? bar.indexOf(shown[slot]) : bar.length;
  }

  bool isInQuickBar(AppEntry a) => _unhidden(_bar).any((k) => _barLocal(k) == a.key);

  /// How many apps the bar holds: one per grid column.
  int get quickBarSlots => _cols > 0 ? _cols : 5;

  bool get quickBarFull => _unhidden(_bar).length >= quickBarSlots;

  /// The bar entries that have a slot. With fewer columns than the bar has
  /// apps (the screen turned, or a column override lowered), the rest keep
  /// their place in the bar for when the room comes back, but meanwhile sit
  /// on the grid rather than vanishing from both.
  Iterable<String> get _shownBar => _unhidden(_bar).take(quickBarSlots);

  /// Apps the grid leaves out: removed from home, hidden, or in the bar.
  Set<String> get _offGrid => {
    ..._excluded,
    ..._hidden,
    if (_settings.quickBar)
      for (final k in _shownBar) _barLocal(k),
  };
  bool isOnHome(AppEntry a) => _slots.containsValue(a.key);

  /// Cells the other phones keep for an app this phone lacks, with that
  /// app's name: the grid draws a ghost there, so it matches the others.
  Map<Cell, String> get ghosts {
    final inputs = [_ghosts, _remote];
    final cached = _ghostsMemo;
    if (cached != null && _same(cached.$1, inputs)) return cached.$2;
    final ghosts = Map<Cell, String>.unmodifiable({for (final e in _ghosts.entries) e.key: _ghostLabel(e.value)});
    _ghostsMemo = (inputs, ghosts);
    return ghosts;
  }

  (List<Object>, Map<Cell, String>)? _ghostsMemo;

  /// Ghost cells a local app borrowed because the grid was full; the grid
  /// draws those apps a little grey.
  Set<Cell> get borrowed => _lent.isEmpty ? const {} : _lent.keys.toSet();

  /// The home grid: which app sits in which cell.
  Map<Cell, AppEntry> get grid {
    final inputs = [_slots, _byKey];
    final cached = _gridMemo;
    if (cached != null && _same(cached.$1, inputs)) return cached.$2;
    final grid = Map<Cell, AppEntry>.unmodifiable({for (final e in _slots.entries) e.key: ?_byKey[e.value]});
    _gridMemo = (inputs, grid);
    return grid;
  }

  (List<Object>, Map<Cell, AppEntry>)? _gridMemo;

  /// Every app that is not hidden, alphabetical: the full list shown when the
  /// search box is focused but empty.
  List<AppEntry> get drawer => [
    for (final a in _apps)
      if (!_hidden.contains(a.key)) a,
  ];

  /// Results for the current query, best first. Hidden apps only show up
  /// when the query is exactly their name. Ties go to the more-launched app.
  List<SearchResult> get results => _results ??= _search();

  /// [results], kept until the query or anything else changes.
  List<SearchResult>? _results;

  @override
  void notifyListeners() {
    _results = null;
    super.notifyListeners();
  }

  List<SearchResult> _search() {
    final q = _query.trim();
    if (q.isEmpty) return List.unmodifiable([for (final a in drawer) SearchResult.app(a)]);
    final folded = foldForSearch(q);
    final letters = folded.replaceAll(' ', '');
    // Typing one more letter can only drop matches: every entry that matches
    // "map" matched "ma" too. So a query that extends the last one only
    // scores the last one's matches, not every app and shortcut again.
    final last = _matched;
    final narrow =
        last != null &&
        identical(last.apps, _apps) &&
        identical(last.shortcuts, _shortcuts) &&
        letters.startsWith(last.letters);
    final counts = totals;
    final scored = <(int, int, SearchResult)>[];
    final apps = <AppEntry>[];
    for (final a in narrow ? last.matchedApps : _apps) {
      final label = _fold(a.label);
      final m = fuzzyMatch(q, a.label, foldedQuery: folded, foldedText: label);
      if (m == null) continue;
      apps.add(a);
      // Hidden apps only show up when the query is exactly their name.
      if (_hidden.contains(a.key) && label != folded) continue;
      scored.add((m.score, counts[a.key] ?? 0, SearchResult.app(a, positions: m.positions)));
    }
    final shortcuts = <ShortcutEntry>[];
    for (final s in narrow ? last.matchedShortcuts : _shortcuts) {
      final m = fuzzyMatch(q, s.label, foldedQuery: folded, foldedText: _fold(s.label));
      if (m == null) continue;
      shortcuts.add(s);
      final owner = _owners[(s.packageName, s.userSerial)];
      if (owner == null || _hidden.contains(owner.key)) continue;
      // A shortcut ranks a little below an app with the same score.
      scored.add((m.score - 1, counts[owner.key] ?? 0, SearchResult.shortcut(s, owner, positions: m.positions)));
    }
    _matched = (apps: _apps, shortcuts: _shortcuts, letters: letters, matchedApps: apps, matchedShortcuts: shortcuts);
    return _ranked(scored);
  }

  /// The entries the last query matched, for narrowing the next one.
  ({
    List<AppEntry> apps,
    List<ShortcutEntry> shortcuts,
    String letters,
    List<AppEntry> matchedApps,
    List<ShortcutEntry> matchedShortcuts,
  })?
  _matched;

  /// [apps] matching [query], ranked the way search ranks them, for pickers
  /// such as the app pair one. An empty query keeps every app in its order.
  List<SearchResult> rankApps(String query, Iterable<AppEntry> apps) {
    final q = query.trim();
    if (q.isEmpty) return [for (final a in apps) SearchResult.app(a)];
    final folded = foldForSearch(q);
    final counts = totals;
    final scored = <(int, int, SearchResult)>[];
    for (final a in apps) {
      final m = fuzzyMatch(q, a.label, foldedQuery: folded, foldedText: _fold(a.label));
      if (m != null) scored.add((m.score, counts[a.key] ?? 0, SearchResult.app(a, positions: m.positions)));
    }
    return _ranked(scored);
  }

  /// Best score first, then the more-launched, then by name.
  static List<SearchResult> _ranked(List<(int, int, SearchResult)> scored) {
    scored.sort((a, b) {
      if (a.$1 != b.$1) return b.$1.compareTo(a.$1);
      if (a.$2 != b.$2) return b.$2.compareTo(a.$2);
      return a.$3.title.toLowerCase().compareTo(b.$3.title.toLowerCase());
    });
    return List.unmodifiable([for (final s in scored) s.$3]);
  }

  /// Lists the apps (and then the shortcuts) again. [apps] is a listing
  /// already under way, such as the one started before the settings were
  /// read at start-up. One refresh runs at a time: calls while one runs
  /// (Android reports a package change in bursts) make it list once more
  /// when it is done, not once per call.
  Future<void> refresh({Future<List<AppEntry>>? apps}) {
    final running = _refreshing;
    if (running != null) {
      _refreshAgain = true;
      return running;
    }
    return _refreshing = _refreshLoop(apps).whenComplete(() => _refreshing = null);
  }

  Future<void>? _refreshing;
  bool _refreshAgain = false;

  Future<void> _refreshLoop(Future<List<AppEntry>>? first) async {
    var listing = first;
    final watch = Bench.refreshStarted();
    var listings = 0;
    do {
      _refreshAgain = false;
      final apps = await (listing ?? source.listApps());
      listing = null;
      listings++;
      _setInstalled(apps);
      store.setAppSnapshot(_installed);
      _loaded = true;
      _place();
      notifyListeners();
      // Another change came in meanwhile: list again before the shortcuts.
      if (_refreshAgain) continue;
      // Shortcuts only matter once someone types, so the apps do not wait for them.
      try {
        _shortcuts = List.unmodifiable(await source.shortcuts());
      } catch (_) {
        _shortcuts = const [];
      }
      notifyListeners();
    } while (_refreshAgain);
    Bench.refreshDone(watch, listings);
  }

  void _setInstalled(List<AppEntry> apps) {
    // The same list as before (most refreshes) keeps every derived map.
    if (_listed != null && listEquals(apps, _listed)) return;
    _listed = List.of(apps);
    _installed = List.unmodifiable(_sortedByLabel(apps));
    _installedByKey = {for (final a in _installed) a.key: a};
    _folded.clear();
    _owners = {};
    for (final a in _installed) {
      final serial = int.tryParse(a.key.substring(a.key.lastIndexOf('#') + 1));
      if (serial != null) _owners.putIfAbsent((a.packageName, serial), () => a);
    }
    _mergePairs();
  }

  static int _byLabel(AppEntry a, AppEntry b) {
    final byLabel = a.label.toLowerCase().compareTo(b.label.toLowerCase());
    return byLabel != 0 ? byLabel : a.key.compareTo(b.key);
  }

  /// [apps] sorted like [_byLabel], lower-casing each label once rather
  /// than on every comparison.
  static List<AppEntry> _sortedByLabel(Iterable<AppEntry> apps) {
    final keyed = [for (final a in apps) (a.label.toLowerCase(), a)];
    keyed.sort((x, y) {
      final byLabel = x.$1.compareTo(y.$1);
      return byLabel != 0 ? byLabel : x.$2.key.compareTo(y.$2.key);
    });
    return [for (final k in keyed) k.$2];
  }

  void _mergePairs() {
    final keys = {for (final a in _installed) a.key};
    final pairs = [
      for (final p in _pairs)
        if (keys.contains(p.first) && keys.contains(p.second)) AppEntry.pair(p),
    ];
    _apps = pairs.isEmpty ? _installed : List.unmodifiable(_sortedByLabel([..._installed, ...pairs]));
    _byKey = pairs.isEmpty ? _installedByKey : {for (final a in _apps) a.key: a};
    final syncKeys = {for (final a in _installed) a.key: appSyncKey(a.key, otherProfile: a.otherProfile)};
    for (final a in _apps) {
      final p = a.pair;
      if (p != null) syncKeys[a.key] = 'pair:${syncKeys[p.first]}|${syncKeys[p.second]}';
    }
    _syncKeys = syncKeys;
    _localKeys = {for (final e in syncKeys.entries) e.value: e.key};
    _totals = null;
  }

  /// The sync key of [key], also for an app that is not installed any more.
  String _syncKeyOf(String key) {
    final known = _syncKeys[key];
    if (known != null) return known;
    if (key.startsWith('pair:')) {
      final parts = key.substring(5).split('|');
      if (parts.length == 2) return 'pair:${_syncKeyOf(parts[0])}|${_syncKeyOf(parts[1])}';
    }
    // Already a sync key: an app another phone has and this one lacks.
    if (!_serialSuffix.hasMatch(key)) return key;
    return appSyncKey(key, otherProfile: !key.endsWith('#0'));
  }

  static final _serialSuffix = RegExp(r'#\d+$');

  /// The installed app with [key], if any.
  AppEntry? appByKey(String key) => _installedByKey[key];

  /// Launch counts with each app's cell, most-launched first; for the stats screen.
  List<AppStat> get stats {
    final cells = {for (final e in _slots.entries) e.value: e.key};
    final bar = _settings.quickBar ? {for (final k in _shownBar) _barLocal(k)} : const <String>{};
    final counts = totals;
    return [
      for (final a in _apps)
        if ((counts[a.key] ?? 0) > 0)
          (app: a, launches: counts[a.key]!, here: _counts[a.key] ?? 0, cell: cells[a.key], inBar: bar.contains(a.key)),
    ]..sort((a, b) => a.launches != b.launches ? b.launches.compareTo(a.launches) : _byLabel(a.app, b.app));
  }

  /// How many launched apps [rarelyUsed] lists after the never launched ones.
  static const rareLaunched = 10;

  /// Installed apps launched least on this phone within the launch window,
  /// fewest first: every app never launched here, then the [rareLaunched]
  /// least launched ones, all but those in [skip]. Suggestions to uninstall.
  List<RareApp> rarelyUsed({Set<String> skip = const {}}) {
    final all = totals;
    final rare = [
      for (final a in _installed)
        if (!skip.contains(a.key)) (app: a, here: _counts[a.key] ?? 0, launches: all[a.key] ?? 0),
    ]..sort((a, b) => a.here != b.here ? a.here.compareTo(b.here) : _byLabel(a.app, b.app));
    return rare.take(rare.where((r) => r.here == 0).length + rareLaunched).toList();
  }

  set query(String value) {
    if (value == _query) return;
    _query = value;
    notifyListeners();
  }

  /// The grid size for a screen with room for [autoRows] by [autoCols]: the
  /// settings' overrides win.
  (int, int) gridSizeFor(int autoRows, int autoCols) =>
      (_settings.gridRows > 0 ? _settings.gridRows : autoRows, _settings.gridCols > 0 ? _settings.gridCols : autoCols);

  /// Tells the controller how many cells the screen has room for. The
  /// settings' overrides win over [autoRows] and [autoCols].
  void setAutoGridSize(int autoRows, int autoCols) {
    final (rows, cols) = gridSizeFor(autoRows, autoCols);
    if (rows == _rows && cols == _cols) return;
    _rows = rows;
    _cols = cols;
    if (rows > 0) {
      _lastRows = rows;
      _switchLayout('${rows}x$cols');
    }
    _place();
    notifyListeners();
  }

  /// Keeps the cells of the size the grid had and brings back those of
  /// [size], if it had that size before. A size the grid never had is
  /// arranged afresh, by launches when that is on.
  void _switchLayout(String size) {
    final from = _layoutSize;
    if (from == size) return;
    _layoutSize = size;
    store.setLayoutSize(size);
    if (from == null) return;
    _layouts = {..._layouts, from: (slots: _slots, lent: _lent, ghosts: _ghosts)};
    final back = _layouts.remove(size);
    if (back != null) {
      _slots = back.slots;
      _lent = back.lent;
      _ghosts = back.ghosts;
      store.setSlots(_slots);
      store.setLent(_lent);
    } else {
      _ghosts = const {};
      if (_settings.autoArrange) _arrangeNow = true;
    }
    store.setGhosts(_ghosts);
    _saveLayouts();
  }

  void _saveLayouts() => store.setLayouts({
    for (final e in _layouts.entries) e.key: (slots: e.value.slots, lent: e.value.lent, ghosts: e.value.ghosts),
  });

  /// After the user changes the grid by hand, the other sizes are arranged
  /// afresh rather than brought back without the change.
  void _forgetLayouts() {
    if (_layouts.isEmpty) return;
    _layouts = {};
    _saveLayouts();
  }

  /// Tells the controller whether the home screen is in front. While it is,
  /// an arrangement by launches waits, so icons never jump under a finger;
  /// it runs when the home screen is left, or on a Home press.
  void setInFront(bool front) {
    if (front == _inFront) return;
    final back = front && _seenInFront;
    _inFront = front;
    _seenInFront = _seenInFront || front;
    // Coming back to the home screen is someone using the phone.
    if (back) _syncIfDue();
    if (!front && _arrangePending) {
      _place(now: true);
      notifyListeners();
    }
  }

  void _place({bool now = false}) {
    if (!_loaded || _rows == 0 || _cols == 0) return;
    // The other phones' cells, with the apps installed here under their app
    // key and the others under their sync key.
    String local(String syncKey) => _localKeys[syncKey] ?? syncKey;
    // Apps in the bar stay out of the grid, also where another phone that
    // has not synced the bar yet still shows them in a cell.
    final inBar = _settings.quickBar ? {for (final k in _shownBar) _syncKeyOf(k)} : const <String>{};
    final shared = _remote.isEmpty
        ? const <Cell, String>{}
        : {
            for (final e in _sharedCells().entries)
              if (!inBar.contains(e.value)) e.key: local(e.value),
          };
    final ghostsBefore = _ghosts;
    if (_settings.autoArrange) {
      _arrange(shared, now: now || _arrangeNow);
    } else {
      _placeKept(shared, local);
    }
    // Kept, so the first frame after a restart has them: with the home
    // screen in front the grid is not arranged again until it is left.
    if (!mapEquals(_ghosts, ghostsBefore)) store.setGhosts(_ghosts);
  }

  /// [sharedCells] of the other phones at this grid height, worked out once
  /// per sync and size rather than on every placement pass (each launch).
  Map<Cell, String> _sharedCells() {
    final cached = _sharedMemo;
    if (cached != null && identical(cached.remote, _remote) && cached.rows == _rows) return cached.cells;
    final cells = sharedCells(_remote, _rows);
    _sharedMemo = (remote: _remote, rows: _rows, cells: cells);
    return cells;
  }

  ({List<DeviceSync> remote, int rows, Map<Cell, String> cells})? _sharedMemo;

  /// Places the apps by [placeHome], keeping placed icons in their cells.
  void _placeKept(Map<Cell, String> shared, String Function(String) local) {
    final next = placeHome(
      slots: _slots,
      rows: _rows,
      cols: _cols,
      installed: {for (final a in _apps) a.key},
      counts: totals,
      excluded: _offGrid,
      shared: shared,
      lent: {for (final e in _lent.entries) e.key: local(e.value)},
    );
    if (!mapEquals(next.slots, _slots)) {
      _slots = next.slots;
      store.setSlots(_slots);
    }
    if (!mapEquals(next.lent, _lent)) {
      _lent = next.lent;
      store.setLent(_lent);
    }
    _ghosts = next.ghosts;
  }

  /// Arranges the grid by launches (see [arrangeHome]); with the home in
  /// front and not [now], only drops the apps that left the grid and leaves
  /// the arrangement for later.
  void _arrange(Map<Cell, String> shared, {required bool now}) {
    final installed = {for (final a in _apps) a.key};
    final excluded = _offGrid;
    bool inGrid(Cell c) => c.row < _rows && c.col < _cols;
    Map<Cell, String> slots;
    if (_inFront && !now && _slots.isNotEmpty) {
      slots = {
        for (final e in _slots.entries)
          if (inGrid(e.key) && installed.contains(e.value) && !excluded.contains(e.value)) e.key: e.value,
      };
      // Nothing moves, but an app that just went away and that the other
      // phones show leaves its ghost, and an app back again takes its
      // ghost's cell.
      final elsewhere = shared.values.toSet();
      final ghosts = <Cell, String>{
        for (final e in _ghosts.entries)
          if (inGrid(e.key) && !slots.containsKey(e.key)) e.key: e.value,
        for (final e in _slots.entries)
          if (inGrid(e.key) && !installed.contains(e.value) && elsewhere.contains(_syncKeyOf(e.value)))
            e.key: _syncKeyOf(e.value),
      };
      _ghosts = {};
      for (final e in ghosts.entries) {
        final back = _localKeys[e.value];
        if (back == null) {
          _ghosts[e.key] = e.value;
        } else if (!excluded.contains(back) && !slots.containsValue(back)) {
          slots[e.key] = back;
        }
      }
      _arrangePending = true;
    } else {
      final next = arrangeHome(
        rows: _rows,
        cols: _cols,
        installed: installed,
        counts: totals,
        excluded: excluded,
        slots: _slots,
        missing: {
          for (final key in shared.values)
            if (!installed.contains(key)) key: _remoteCounts[key] ?? 0,
        },
        tieKey: (key) => _syncKeys[key] ?? key,
      );
      slots = next.slots;
      _ghosts = next.ghosts;
      _arrangePending = false;
      _arrangeNow = false;
    }
    if (!mapEquals(slots, _slots)) {
      _slots = slots;
      store.setSlots(_slots);
    }
    if (_lent.isNotEmpty) {
      _lent = const {};
      store.setLent(_lent);
    }
  }

  /// Launches [app] (both apps of a pair), counts the launch, and clears the search.
  Future<bool> launch(AppEntry app) async {
    final pair = app.pair;
    final watch = Bench.launchStarted();
    final bool ok;
    if (pair != null) {
      final first = appByKey(pair.first), second = appByKey(pair.second);
      ok = first != null && second != null && await source.launchPair(first, second) != PairOutcome.failed;
    } else {
      ok = await source.launch(app);
    }
    Bench.launchDone(watch);
    if (!ok) return false;
    _applyWindow();
    final day = (_days[app.key] ??= {});
    final today = launchDay(_clock());
    day[today] = (day[today] ?? 0) + 1;
    _counts = {..._counts, app.key: (_counts[app.key] ?? 0) + 1};
    _totals = null;
    store.setLaunchDays(_days);
    _query = '';
    _place();
    notifyListeners();
    return true;
  }

  Future<bool> launchResult(SearchResult r) async {
    if (r.app != null) return launch(r.app!);
    final ok = await source.startShortcut(r.shortcut!);
    if (ok) query = '';
    return ok;
  }

  /// Launches the best result, as Enter in the search box does.
  Future<bool> launchTopMatch() async {
    if (_query.trim().isEmpty) return false;
    final r = results;
    if (r.isEmpty) return false;
    return launchResult(r.first);
  }

  /// Takes [app] off the home grid and keeps it off until pinned again.
  void removeFromHome(AppEntry app) {
    _excluded.add(app.key);
    store.setExcluded(_excluded);
    _slots = {
      for (final e in _slots.entries)
        if (e.value != app.key) e.key: e.value,
    };
    store.setSlots(_slots);
    // The icons after it close the gap when the home screen is next left.
    if (_settings.autoArrange) _place();
    notifyListeners();
  }

  /// Puts [app] on the home grid in the first free cell.
  void pinToHome(AppEntry app) {
    _forgetLayouts();
    _excluded.remove(app.key);
    store.setExcluded(_excluded);
    if (_settings.autoArrange) {
      // After the ranked apps; an app with launches moves to its rank later.
      final free = rankOrder(_rows, _cols).where((c) => !_slots.containsKey(c) && !_ghosts.containsKey(c)).firstOrNull;
      if (free != null && !_slots.containsValue(app.key)) {
        _slots = {..._slots, free: app.key};
        store.setSlots(_slots);
      }
      _place();
      notifyListeners();
      return;
    }
    var slots = pinApp(_slots, app.key, _rows, _cols, skip: _ghosts.keys.toSet());
    // With every other cell taken, the app borrows a ghost's cell.
    final ghost = fillOrder(_rows, _cols).where(_ghosts.containsKey).firstOrNull;
    if (!slots.containsValue(app.key) && ghost != null) {
      slots = {...slots, ghost: app.key};
      _lent = {..._lent, ghost: _ghosts[ghost]!};
      store.setLent(_lent);
    }
    _slots = slots;
    store.setSlots(_slots);
    _place();
    notifyListeners();
  }

  /// Puts [app] into the quick launch bar at [at] (the end by default),
  /// shifting the apps from there on to the right, and takes it off the
  /// grid. False when the bar is full or [app] is hidden: it would not show,
  /// and a synced bar may already hold it (see [_unhidden]).
  bool addToQuickBar(AppEntry app, {int? at}) {
    if (isInQuickBar(app)) return true;
    if (isHidden(app) || quickBarFull) return false;
    final bar = [..._bar];
    bar.insert(_barIndex(bar, at), app.key);
    _setBar(bar);
    _slots = {
      for (final e in _slots.entries)
        if (e.value != app.key) e.key: e.value,
    };
    store.setSlots(_slots);
    _place();
    notifyListeners();
    return true;
  }

  /// Takes the bar entry [key] out of the bar; its app goes back to the grid
  /// (when the home screen is next left, arranged by launches).
  void removeFromQuickBar(String key) {
    if (!_bar.contains(key)) return;
    _setBar([..._bar.where((k) => k != key)]);
    _place();
    notifyListeners();
  }

  /// Moves the bar entry [key] to slot [to]. One that stays in its slot is no
  /// change, so it does not reorder the bar around a hidden app's entry.
  void moveInQuickBar(String key, int to) {
    final shown = _unhidden(_bar);
    final from = shown.indexOf(key);
    if (from < 0 || from == to.clamp(0, shown.length - 1)) return;
    final bar = [..._bar]..remove(key);
    bar.insert(_barIndex(bar, to), key);
    _setBar(bar);
    notifyListeners();
  }

  void _setBar(List<String> bar, {DateTime? changed}) {
    _bar = List.unmodifiable(bar);
    _barChanged = changed ?? _clock();
    store.setQuickBar(_bar);
    store.setQuickBarChanged(_barChanged!);
  }

  void setHidden(AppEntry app, bool hide) {
    // Out of the bar first: once hidden, the app no longer counts as in it.
    if (hide && isInQuickBar(app)) _setBar([..._bar.where((k) => _barLocal(k) != app.key)]);
    // Replaced, not changed in place: [quickBar] is memoized by its identity.
    _hidden = hide ? {..._hidden, app.key} : _hidden.difference({app.key});
    store.setHidden(_hidden);
    if (hide) {
      _slots = {
        for (final e in _slots.entries)
          if (e.value != app.key) e.key: e.value,
      };
      store.setSlots(_slots);
    }
    _place();
    notifyListeners();
  }

  /// Saves a pair of [first] on top and [second] below; replaces a pair of the same two apps.
  AppPair addPair(AppEntry first, AppEntry second, {String? name}) {
    final pair = AppPair(
      name: (name ?? '').trim().isEmpty ? '${first.label} + ${second.label}' : name!.trim(),
      first: first.key,
      second: second.key,
    );
    _pairs = [..._pairs.where((p) => p.key != pair.key), pair];
    store.setPairs(_pairs);
    _mergePairs();
    _place();
    notifyListeners();
    return pair;
  }

  void removePair(AppPair pair) {
    _pairs = [..._pairs.where((p) => p.key != pair.key)];
    store.setPairs(_pairs);
    _mergePairs();
    _place();
    notifyListeners();
  }

  /// Re-reads everything from the store, after a settings import.
  void reload() {
    _load();
    _mergePairs();
    _rows = 0;
    _cols = 0;
    notifyListeners();
  }

  void updateSyncConfig(SyncConfig c) {
    if (c.enabled && !_sync.enabled) {
      _syncSince = _clock();
      store.setSyncSince(_syncSince!);
    }
    _sync = c;
    store.setSyncConfig(c);
    notifyListeners();
  }

  /// Automatic syncs run at most this often, and a failed one is retried
  /// after this long.
  static const syncInterval = Duration(hours: 1);

  /// With no sync for this long, the home screen asks to check sync.
  static const syncWarnAfter = Duration(days: 7);

  /// Sync is on but has not worked for [syncWarnAfter].
  bool get syncOverdue {
    if (!_sync.enabled) return false;
    final since = _lastSync ?? _syncSince;
    return since != null && _clock().difference(since) > syncWarnAfter;
  }

  /// An automatic sync, run only when someone uses the home screen (a Home
  /// press, or coming back to it) and at most once per [syncInterval], counted
  /// from the last attempt, so a failed one waits as long. Nothing syncs on a
  /// timer or in the background.
  void _syncIfDue() {
    if (!_sync.ready || !_loaded || _lastRows == 0) return;
    final last = _lastAttempt;
    if (last != null && _clock().difference(last) < syncInterval) return;
    sync().ignore();
  }

  /// "Sync now": like [sync], but throws [SyncException] when it fails.
  Future<void> syncNow() => sync(explicit: true);

  /// Writes this phone's file and reads the other phones'. An automatic sync
  /// fails silently (the server may simply be down); an [explicit] one
  /// throws [SyncException].
  Future<void> sync({bool explicit = false}) async {
    final running = _syncing;
    if (running != null) {
      try {
        await running;
      } catch (_) {}
    }
    final run = _syncOnce();
    _syncing = run;
    try {
      await run;
    } on SyncException {
      if (explicit) rethrow;
    } catch (e) {
      if (explicit) throw SyncException('Sync failed: ${_describe(e)}');
    } finally {
      if (identical(_syncing, run)) _syncing = null;
    }
  }

  /// How long one request to the bucket may take. The S3 client sets no
  /// timeout of its own, so a server that accepts the connection and never
  /// answers would hold the sync (and a "Sync now" waiting behind it) for
  /// as long as the socket lives.
  static const syncRequestTimeout = Duration(seconds: 30);

  static Future<T> _net<T>(Future<T> request) => request.timeout(
    syncRequestTimeout,
    onTimeout: () => throw const SyncException('Sync failed: the server did not answer within 30 seconds.'),
  );

  static String _describe(Object e) {
    final text = e.toString().replaceFirst(RegExp(r'^\w*(Exception|Error): '), '');
    return text.length > 200 ? '${text.substring(0, 200)}…' : text;
  }

  Future<void> _syncOnce() async {
    _lastAttempt = _clock();
    await store.setLastSyncAttempt(_lastAttempt!);
    if (!_sync.enabled) throw const SyncException('Sync is off.');
    final config = _sync.s3;
    if (!config.hasCredentials) throw const SyncException('Enter the access key ID and the secret key.');
    if (!_loaded || _lastRows == 0) throw const SyncException('The home screen is not ready yet.');
    final S3ObjectClient client;
    try {
      client = _s3Client(config);
    } on S3ConfigException catch (e) {
      throw SyncException('Check the sync settings: ${e.message}');
    }
    final device = store.deviceId;
    final rows = _lastRows;
    final labels = {for (final a in _apps) a.key: a.label};
    // Each phone keeps a bar of its own unless the bar's sync is on.
    final syncBar = _sync.quickBar;
    DeviceSync mine() => DeviceSync(
      device: device,
      name: _sync.deviceName,
      updatedAt: _clock(),
      counts: {
        for (final e in counts.entries)
          if (e.value > 0) _syncKeyOf(e.key): e.value,
      },
      days: {for (final e in _days.entries) _syncKeyOf(e.key): e.value},
      windowDays: _settings.launchWindowDays,
      cells: {
        for (final e in _slots.entries)
          if (e.key.row < rows) flipRows(e.key, rows): _syncKeyOf(e.value),
      },
      labels: {
        for (final e in _slots.entries)
          if (e.key.row < rows && labels[e.value] != null) _syncKeyOf(e.value): labels[e.value]!,
        if (syncBar)
          for (final k in _bar)
            if (labels[_barLocal(k)] != null) _syncKeyOf(k): labels[_barLocal(k)]!,
      },
      bar: !syncBar || _barChanged == null ? null : [for (final k in _bar) _syncKeyOf(k)],
      barChanged: syncBar ? _barChanged : null,
    );
    final own = '$syncPrefix$device.json';
    final before = mine();
    await _net(client.putObject(own, utf8.encode(before.encode())));
    // The other phones' files are fetched at once, not one after another,
    // so a sync takes one round trip for them however many phones there are.
    Future<DeviceSync?> fetch(String key) async {
      final List<int> bytes;
      try {
        bytes = await _net(client.getObject(key));
      } catch (e) {
        if (isMissingObjectError(e)) return null;
        rethrow;
      }
      final d = DeviceSync.decode(utf8.decode(bytes, allowMalformed: true));
      return d != null && d.device != device ? d : null;
    }

    final keys = [
      for (final key in await _net(client.listKeys(prefix: syncPrefix)))
        if (key != own && key.endsWith('.json')) key,
    ];
    final remote = [for (final d in await Future.wait(keys.map(fetch))) ?d];
    remote.sort((a, b) => a.device.compareTo(b.device));
    _remote = remote;
    _applyWindow(force: true);
    _lastSync = _clock();
    await store.setRemote(remote);
    await store.setLastSync(_lastSync!);
    // Arranged by launches, the grid already follows the counts of all phones.
    final adopted =
        remote.isNotEmpty && !store.metOtherPhones && !_settings.autoArrange && _adoptBusiestGrid(before, rows);
    if (remote.isNotEmpty) await store.setMetOtherPhones(true);
    // A bar changed on another phone after this one's replaces it whole, also
    // with apps hidden here, which [_unhidden] keeps from showing.
    final bar = syncBar ? newerBar(remote, _barChanged) : null;
    if (bar != null) _setBar([for (final k in bar.bar!) _localKeys[k] ?? k], changed: bar.barChanged);
    _place();
    notifyListeners();
    // The others should see the grid this phone took over or arranged at once.
    final after = mine();
    if (adopted || bar != null || !mapEquals(after.cells, before.cells)) {
      await _net(client.putObject(own, utf8.encode(after.encode())));
    }
  }

  /// On the first sync that finds other phones: when one of them has more
  /// launches than this phone ([mine]), its grid replaces this phone's.
  /// Apps it lacks lose their cells and are placed again; its cells for apps
  /// this phone lacks show ghosts (see [_place]).
  bool _adoptBusiestGrid(DeviceSync mine, int rows) {
    final busiest = ([..._remote, mine]..sort(byLaunches)).first;
    if (identical(busiest, mine)) return false;
    final hidden = _offGrid;
    final slots = <Cell, String>{};
    for (final e in busiest.cells.entries) {
      if (e.key.row >= rows) continue;
      final key = _localKeys[e.value];
      if (key != null && !hidden.contains(key)) slots[flipRows(e.key, rows)] = key;
    }
    _slots = slots;
    _lent = const {};
    store.setSlots(_slots);
    store.setLent(_lent);
    _forgetLayouts();
    return true;
  }

  /// Saves the export file where the user picks. The file's name, or null when cancelled.
  Future<String?> exportSettings({DateTime? now}) {
    final at = now ?? DateTime.now();
    return source.saveTextFile(
      suggestedSettingsFileName(at),
      encodeSettingsBackup(LauncherBackup.fromStore(store, now: _clock()), exportedAt: at),
    );
  }

  /// Imports a file the user picks; false when cancelled. Throws
  /// [SettingsImportException] for a bad file, before anything is changed.
  Future<bool> importSettings() async {
    final text = await source.openTextFile();
    if (text == null) return false;
    await decodeSettingsBackup(text).applyTo(store, now: _clock());
    _forgetLayouts();
    reload();
    return true;
  }

  void toggleQuickHide() {
    _quickHide = !_quickHide;
    store.setQuickHide(_quickHide);
    notifyListeners();
  }

  void updateSettings(LauncherSettings s) {
    // Turned on in settings, the arrangement shows on the way back home.
    if (s.autoArrange && !_settings.autoArrange) _arrangeNow = true;
    // The bar's apps leave or rejoin the grid, which also changes its size.
    if (s.quickBar != _settings.quickBar && s.autoArrange) _arrangeNow = true;
    if (s.autoArrange != _settings.autoArrange) _forgetLayouts();
    // Another window ranks the apps anew, shown on the way back home.
    final window = s.launchWindowDays != _settings.launchWindowDays;
    if (window && s.autoArrange) _arrangeNow = true;
    _settings = s;
    store.setSettings(s);
    if (window) _applyWindow(force: true);
    // A changed override takes effect on the next layout pass.
    _rows = 0;
    _cols = 0;
    notifyListeners();
  }

  void _onEvent(AppSourceEvent event) {
    switch (event) {
      case AppSourceEvent.packagesChanged:
        // A failed listing keeps the list there was; the next change lists again.
        refresh().catchError((Object _) {});
      case AppSourceEvent.homePressed || AppSourceEvent.homeReturned:
        _query = '';
        homePresses++;
        homeFromApp = event == AppSourceEvent.homeReturned;
        if (_arrangePending) _place(now: true);
        notifyListeners();
        _syncIfDue();
    }
  }

  @override
  void dispose() {
    _subscription.cancel();
    super.dispose();
  }
}
