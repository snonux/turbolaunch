/// S3 sync of launch counts and home cells between phones.
///
/// Every phone writes one file of its own, `<prefix><device id>.json`, and
/// reads the others'; nothing is ever overwritten by another phone. A file
/// holds that phone's own launch counts and its home cells. Each phone adds
/// the other phones' counts to its own, and an app it has not placed yet goes
/// to the cell the other phones give it (see [placeHome]).
///
/// The first time a phone meets other phones, it takes over the grid of the
/// phone with the most launches, if that is another phone. After that, a
/// placed icon never moves again. A cell the others keep for an app this
/// phone lacks shows a ghost of that app, named from the [DeviceSync.labels].
///
/// With [SyncConfig.quickBar] on, the quick launch bar travels in the same
/// files: each phone sends its bar with the time it last changed, and the
/// newest change wins ([newerBar]). Off, a phone neither sends nor takes one.
///
/// Apps are named across phones by their sync key, the app key without the
/// user serial (serials differ between phones): `package/activity` for the
/// phone's own profile, `package/activity#work` for another profile, and
/// `pair:<sync key>|<sync key>` for an app pair. Rows count from the bottom,
/// where the grid starts filling, so phones with more or fewer rows agree on
/// the cells nearest the search box.
library;

import 'dart:convert';
import 'dart:math';

import 'home_grid.dart';
import 'launch_log.dart';
import 's3_config.dart';

const String kSyncFormat = 'turbolaunch-sync';
const int kSyncFormatVersion = 1;

/// Where the device files live in the bucket.
const String kSyncPrefix = 'turbolaunch/devices/';

/// The sync key of an app with [key] (`package/activity#serial`).
String appSyncKey(String key, {required bool otherProfile}) {
  final hash = key.lastIndexOf('#');
  final base = hash < 0 ? key : key.substring(0, hash);
  return otherProfile ? '$base#work' : base;
}

/// A random id for this phone's file.
String newDeviceId([Random? random]) {
  final r = random ?? Random.secure();
  return List.generate(8, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// Sync settings: off until switched on, with Quicklog's Garage defaults.
class SyncConfig {
  const SyncConfig({
    this.enabled = false,
    this.endpoint = '',
    this.region = '',
    this.bucket = '',
    this.accessKeyId = '',
    this.secretAccessKey = '',
    this.deviceName = '',
    this.quickBar = false,
  });

  final bool enabled;
  final String endpoint;
  final String region;
  final String bucket;
  final String accessKeyId;
  final String secretAccessKey;

  /// Shown in the other phones' stats; the device id when empty.
  final String deviceName;

  /// Whether the quick launch bar syncs too; off by default, so each phone
  /// keeps a bar of its own (Paul, 2026-10-16).
  final bool quickBar;

  S3Config get s3 => S3Config.fromRaw(
    endpoint: endpoint,
    region: region,
    bucket: bucket,
    accessKeyId: accessKeyId,
    secretAccessKey: secretAccessKey,
  );

  bool get ready => enabled && s3.hasCredentials;

  SyncConfig copyWith({
    bool? enabled,
    String? endpoint,
    String? region,
    String? bucket,
    String? accessKeyId,
    String? secretAccessKey,
    String? deviceName,
    bool? quickBar,
  }) => SyncConfig(
    enabled: enabled ?? this.enabled,
    endpoint: endpoint ?? this.endpoint,
    region: region ?? this.region,
    bucket: bucket ?? this.bucket,
    accessKeyId: accessKeyId ?? this.accessKeyId,
    secretAccessKey: secretAccessKey ?? this.secretAccessKey,
    deviceName: deviceName ?? this.deviceName,
    quickBar: quickBar ?? this.quickBar,
  );

  Map<String, Object> toJson() => {
    'enabled': enabled,
    'endpoint': endpoint,
    'region': region,
    'bucket': bucket,
    'accessKeyId': accessKeyId,
    'secretAccessKey': secretAccessKey,
    'deviceName': deviceName,
    'quickBar': quickBar,
  };

  factory SyncConfig.fromJson(Map<Object?, Object?> j) {
    String s(String k) => j[k] is String ? j[k] as String : '';
    return SyncConfig(
      enabled: j['enabled'] == true,
      endpoint: s('endpoint'),
      region: s('region'),
      bucket: s('bucket'),
      accessKeyId: s('accessKeyId'),
      secretAccessKey: s('secretAccessKey'),
      deviceName: s('deviceName'),
      quickBar: j['quickBar'] == true,
    );
  }
}

/// One phone's file: its own launch counts and home cells, by sync key.
class DeviceSync {
  const DeviceSync({
    required this.device,
    this.name = '',
    this.updatedAt,
    this.counts = const {},
    this.days,
    this.windowDays,
    this.cells = const {},
    this.labels = const {},
    this.bar,
    this.barChanged,
  });

  final String device;
  final String name;
  final DateTime? updatedAt;

  /// The phone's launches within its own window, as it counted them when it
  /// wrote the file. Files from before the window count every launch.
  final Map<String, int> counts;

  /// The phone's launches per app and day, so each phone counts them over
  /// its own window, also when the file is old. Null in files from before
  /// the window, which only have [counts].
  final LaunchDays? days;

  /// The phone's launch window in days (0 for every launch); null in files
  /// from before the window, which counted every launch.
  final int? windowDays;

  /// The launches from [start] on (see [windowStart]), from [days] when the
  /// file has them, else the file's [counts].
  Map<String, int> countsSince(String start) => days == null ? counts : windowCounts(days!, start);

  /// Home cells with rows counted from the bottom (0 is the bottom row).
  final Map<Cell, String> cells;

  /// The names of the apps in [cells], by sync key, for the ghosts on phones
  /// that lack them, and of the apps in [bar]. Files from before ghosts have none.
  final Map<String, String> labels;

  /// The phone's quick launch bar, left to right, by sync key, and when it
  /// was last changed; the newest change wins on every phone. Null in files
  /// from before the bar, and while the bar was never changed.
  final List<String>? bar;
  final DateTime? barChanged;

  String get label => name.trim().isEmpty ? device : name.trim();

  Map<String, Object?> toJson() => {
    'format': kSyncFormat,
    'formatVersion': kSyncFormatVersion,
    'device': device,
    'name': name,
    'updatedAt': ?updatedAt?.toUtc().toIso8601String(),
    'counts': counts,
    'days': ?days,
    'windowDays': ?windowDays,
    'cells': {for (final e in cells.entries) e.key.toString(): e.value},
    'labels': labels,
    'bar': ?bar,
    'barChanged': ?barChanged?.toUtc().toIso8601String(),
  };

  String encode() => jsonEncode(toJson());

  /// Null for anything that is not a sync file this version reads.
  static DeviceSync? fromJson(Object? j) {
    if (j is! Map || j['format'] != kSyncFormat) return null;
    final version = j['formatVersion'];
    if (version is! int || version < 1 || version > kSyncFormatVersion) return null;
    final device = j['device'];
    if (device is! String || device.isEmpty) return null;
    final counts = j['counts'], cells = j['cells'], labels = j['labels'];
    final updatedAt = j['updatedAt'], windowDays = j['windowDays'];
    final bar = j['bar'], barChanged = j['barChanged'];
    final changed = barChanged is String ? DateTime.tryParse(barChanged) : null;
    return DeviceSync(
      device: device,
      name: j['name'] is String ? j['name'] as String : '',
      updatedAt: updatedAt is String ? DateTime.tryParse(updatedAt) : null,
      counts: {
        if (counts is Map)
          for (final e in counts.entries)
            if (e.key is String && e.value is int && (e.value as int) > 0) e.key as String: e.value as int,
      },
      days: parseLaunchDays(j['days']),
      windowDays: windowDays is int && windowDays >= 0 ? windowDays : null,
      cells: {
        if (cells is Map)
          for (final e in cells.entries)
            if (e.key is String && Cell.parse(e.key as String) != null && e.value is String)
              Cell.parse(e.key as String)!: e.value as String,
      },
      labels: {
        if (labels is Map)
          for (final e in labels.entries)
            if (e.key is String && e.value is String && (e.value as String).trim().isNotEmpty)
              e.key as String: e.value as String,
      },
      bar: changed != null && bar is List
          ? [
              for (final k in bar)
                if (k is String && k.isNotEmpty) k,
            ]
          : null,
      barChanged: bar is List ? changed : null,
    );
  }

  static DeviceSync? decode(String text) {
    try {
      return fromJson(jsonDecode(text));
    } on FormatException {
      return null;
    }
  }
}

/// A cell counted from the top of a [rows]-row grid, counted from the bottom, and back.
Cell flipRows(Cell c, int rows) => Cell(rows - 1 - c.row, c.col);

/// The other phones' launch counts from [start] on, added up per sync key.
Map<String, int> remoteCounts(Iterable<DeviceSync> remote, {String start = ''}) {
  final sum = <String, int>{};
  for (final d in remote) {
    for (final e in d.countsSince(start).entries) {
      sum[e.key] = (sum[e.key] ?? 0) + e.value;
    }
  }
  return sum;
}

/// The other phones whose launch window is not [windowDays]: files from
/// before the window count every launch.
List<DeviceSync> otherWindows(Iterable<DeviceSync> remote, int windowDays) => [
  for (final d in remote)
    if ((d.windowDays ?? 0) != windowDays) d,
];

/// The warning for [others], the phones from [otherWindows]; null when
/// every phone counts the same window.
String? windowWarning(List<DeviceSync> others) {
  if (others.isEmpty) return null;
  final which = [
    for (final d in others)
      '${d.label} counts ${d.windowDays == null ? 'all launches (an older TurboLaunch)' : describeWindow(d.windowDays!)}',
  ].join(', ');
  return 'Your phones count launches over different windows: $which. '
      'Set the same window on every phone, or the summed counts mix them.';
}

/// The newest quick launch bar of [remote], if one was changed after
/// [since] (null: this phone never changed its bar).
DeviceSync? newerBar(Iterable<DeviceSync> remote, DateTime? since) {
  DeviceSync? newest;
  for (final d in remote) {
    final at = d.barChanged;
    if (at == null || d.bar == null) continue;
    if (since != null && !at.isAfter(since)) continue;
    if (newest == null || at.isAfter(newest.barChanged!)) newest = d;
  }
  return newest;
}

/// How many launches [d] has made, which decides whose grid wins.
int launchesOf(DeviceSync d) => d.counts.values.fold(0, (sum, n) => sum + n);

/// Orders phones by launches, most first, then by device id, so every phone
/// ranks them the same way.
int byLaunches(DeviceSync a, DeviceSync b) {
  final byCount = launchesOf(b).compareTo(launchesOf(a));
  return byCount != 0 ? byCount : a.device.compareTo(b.device);
}

/// Where the other phones have their apps, as cells of this phone's
/// [rows]-row grid (counted from the top). When phones disagree, about a cell
/// or about an app's cell, the phone with the most launches wins.
Map<Cell, String> sharedCells(Iterable<DeviceSync> remote, int rows) {
  final shared = <Cell, String>{};
  final taken = <String>{};
  for (final d in remote.toList()..sort(byLaunches)) {
    final cells = d.cells.keys.where((c) => c.row < rows).toList()..sort();
    for (final b in cells) {
      final cell = flipRows(b, rows), key = d.cells[b]!;
      if (shared.containsKey(cell) || taken.contains(key)) continue;
      shared[cell] = key;
      taken.add(key);
    }
  }
  return shared;
}

/// The name of the app with [syncKey], as the busiest phone that has it in a
/// cell calls it; else made up from the key (`org.maps/org.maps.Main` gives
/// `maps`), for files from before ghosts.
String ghostLabel(Iterable<DeviceSync> remote, String syncKey) => ghostLabels(remote)(syncKey);

/// [ghostLabel] for many keys: the phones are ranked and their labels merged
/// once, so each key is a single lookup.
String Function(String syncKey) ghostLabels(Iterable<DeviceSync> remote) {
  final labels = <String, String>{};
  for (final d in remote.toList()..sort(byLaunches)) {
    for (final e in d.labels.entries) {
      labels.putIfAbsent(e.key, () => e.value);
    }
  }
  String label(String syncKey) {
    final known = labels[syncKey];
    if (known != null) return known;
    if (syncKey.startsWith('pair:')) {
      final parts = syncKey.substring(5).split('|');
      if (parts.length == 2) return '${label(parts[0])} | ${label(parts[1])}';
    }
    final hash = syncKey.lastIndexOf('#');
    final base = hash < 0 ? syncKey : syncKey.substring(0, hash);
    final package = base.split('/').first;
    return package.substring(package.lastIndexOf('.') + 1);
  }

  return label;
}
