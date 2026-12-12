import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pirate_tavern/abordage/mpegts.dart';
import 'package:pirate_tavern/abordage/playout.dart';
import 'package:pirate_tavern/abordage/wire.dart';

void main() {
  test(
    'late packets retain the original frame cadence within the jitter buffer',
    () {
      final queue = LanPlayout();
      final sent = <int>[];
      void send(Uint8List v) => sent.add(v.first);
      expect(queue.add(Uint8List.fromList([1]), 2000, 10), isTrue);
      expect(queue.add(Uint8List.fromList([2]), 2008, 43), isTrue);
      expect(queue.add(Uint8List.fromList([3]), 2017, 43), isTrue);
      queue.flush(64, send);
      expect(sent, isEmpty);
      queue.flush(65, send);
      expect(sent, [1]);
      queue.flush(73, send);
      expect(sent, [1, 2]);
      queue.flush(82, send);
      expect(sent, [1, 2, 3]);
      expect(queue.queuedBytes, 0);
    },
  );

  test(
    'playout bounds stale and oversized queues, recovers across timestamp wrap',
    () {
      final queue = LanPlayout();
      final ts = Uint8List(188);
      expect(queue.add(ts, 0xffffffff, 0), isTrue);
      queue.flush(60, (_) {});
      expect(queue.add(ts, 65, 66), isTrue);
      queue.flush(122, (_) {});
      expect(queue.depth, 0);
      expect(queue.add(ts, 70, 71), isTrue);
      expect(queue.add(ts, 1000, 1001), isFalse);
      expect(queue.queuedBytes, 0);
      expect(queue.add(Uint8List(2 * 1024 * 1024 + 1), 1002, 1003), isFalse);
      expect(queue.depth, 0);
    },
  );

  test(
    'stalled decoder only restarts if traffic continues and progress stops',
    () {
      final guard = PlaybackWatchdog();
      for (int t = 1; t <= 360; t++) {
        expect(
          guard.stalled(now: t * 1000, pts: t.toDouble(), bytes: t * 1000),
          isFalse,
        );
      }
      expect(guard.stalled(now: 363000, pts: 360, bytes: 360000), isFalse);
      expect(guard.stalled(now: 364000, pts: 360, bytes: 361000), isTrue);
      guard.restarted(364000);
      expect(guard.stalled(now: 365000, pts: null, bytes: 362000), isFalse);
      expect(guard.stalled(now: 366000, pts: 0.2, bytes: 363000), isFalse);
      expect(guard.stalled(now: 367000, pts: 1.2, bytes: 364000), isFalse);
      expect(guard.restarts, 1);
      guard.restarted(372000);
      guard.restarted(382000);
      expect(guard.exhausted, isTrue);
      guard.stalled(now: 445000, pts: 60, bytes: 500000);
      expect(guard.exhausted, isFalse);
    },
  );

  test(
    'recovery after a missing block does not pass damaged video to the decoder',
    () {
      final gate = TsJoinGate();
      final key = Uint8List(188)..setAll(0, [0x47, 0x41, 0, 0x30, 1, 0x40]);
      final delta = Uint8List(188)..setAll(0, [0x47, 0x01, 0, 0x10]);
      expect(gate.push(key), [key]);
      expect(gate.push(delta), [delta]);
      gate.reset();
      expect(gate.push(delta), isEmpty);
      expect(gate.push(key), [key]);
    },
  );

  test(
    'replay ring handles reordering and gaps longer than the whole window',
    () {
      final ring = ReplayWindow();
      expect(ring.accept(0), isTrue);
      expect(ring.accept(1), isTrue);
      expect(ring.accept(257), isTrue);
      expect(ring.accept(2), isTrue);
      expect(ring.accept(2), isFalse);
      expect(ring.accept(1), isFalse);
      expect(ring.accept(0xffffffff), isTrue);
      expect(ring.accept(0xffffffff), isFalse);
    },
  );
}
