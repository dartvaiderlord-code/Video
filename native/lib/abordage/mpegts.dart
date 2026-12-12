import 'dart:collection';
import 'dart:typed_data';

// Our MPEG-TS video PID is explicitly 256. Start only at a random-access PES;
// otherwise a late join can initialize a hardware decoder without SPS/PPS.
int _keyframeOffset(Uint8List ts) {
  for (var i = 0; i + 188 <= ts.length; i += 188) {
    if (ts[i] != 0x47 || (ts[i + 1] & 0x40) == 0) continue;
    final pid = ((ts[i + 1] & 0x1f) << 8) | ts[i + 2];
    if (pid == 256 &&
        (ts[i + 3] & 0x20) != 0 &&
        ts[i + 4] >= 1 &&
        (ts[i + 5] & 0x40) != 0) {
      return i;
    }
  }
  return -1;
}

bool startsKeyframe(Uint8List ts) => _keyframeOffset(ts) >= 0;

class TsJoinGate {
  bool ready = false;
  bool _recovering = false;
  final _preroll = Queue<Uint8List>();
  void reset() {
    ready = false;
    _recovering = true;
    _preroll.clear();
  }

  List<Uint8List> push(Uint8List ts) {
    if (ready) return [ts];
    final at = _keyframeOffset(ts);
    if (at >= 0) {
      ready = true;
      final result = [..._preroll, ts];
      _preroll.clear();
      if (!_recovering) return result;
      // Keep the latest PAT/PMT before the IDR. Never send any stale
      // dependent pictures from the preroll after a discontinuity.
      _recovering = false;
      for (var block = result.length - 1; block >= 0; block--) {
        final packet = result[block];
        final end = block == result.length - 1 ? at : packet.length;
        for (var i = end - 188; i >= 0; i -= 188) {
          if (packet[i] == 0x47 &&
              (packet[i + 1] & 0x1f) == 0 &&
              packet[i + 2] == 0) {
            return [
              Uint8List.sublistView(packet, i),
              ...result.skip(block + 1),
            ];
          }
        }
      }
      return [at == 0 ? ts : Uint8List.sublistView(ts, at)];
    }
    _preroll.add(ts);
    while (_preroll.length > 2) {
      _preroll.removeFirst();
    }
    return [];
  }
}
