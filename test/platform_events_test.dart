import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbolaunch/services/app_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Home presses and package changes share one listener on the event channel', () async {
    var listens = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      const EventChannel('launcher_platform/events'),
      MockStreamHandler.inline(
        onListen: (args, sink) {
          listens++;
          sink.success('home');
          sink.success('packages:org.example.maps,org.example.notes');
          sink.success('packages');
        },
      ),
    );
    final source = PlatformAppSource();
    final events = <AppSourceEvent>[];
    final changed = <Set<String>?>[];
    source.events.listen(events.add);
    source.changedPackages.listen(changed.add);
    await pumpEventQueue();
    // The Android side has one sink: a second listen would take the events
    // away from the first.
    expect(listens, 1);
    expect(events, [AppSourceEvent.homePressed, AppSourceEvent.packagesChanged, AppSourceEvent.packagesChanged]);
    expect(changed, [
      {'org.example.maps', 'org.example.notes'},
      null,
    ]);
  });
}
