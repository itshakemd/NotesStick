import 'package:flutter_test/flutter_test.dart';
import 'package:notesstick/ble/clip_persistence.dart';

void main() {
  test('acknowledges only after persistence finishes', () async {
    final events = <String>[];

    final result = await persistClipBeforeAcknowledging(
      persist: () async {
        events.add('saved');
        return 'note';
      },
      acknowledge: () async => events.add('acknowledged'),
    );

    expect(result, 'note');
    expect(events, ['saved', 'acknowledged']);
  });

  test('does not acknowledge when persistence fails', () async {
    var acknowledged = false;

    await expectLater(
      persistClipBeforeAcknowledging<void>(
        persist: () async => throw StateError('storage unavailable'),
        acknowledge: () async {
          acknowledged = true;
        },
      ),
      throwsStateError,
    );

    expect(acknowledged, isFalse);
  });
}
