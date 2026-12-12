import 'dart:collection';
import 'dart:typed_data';

/// Restore the sender's cadence after Wi-Fi bursts and short retransmissions.
/// Times are relative to the first block, no wall-clock synchronisation needed.
class LanPlayout {
  static const delayMs = 55;
  final _queue = Queue<(int, Uint8List)>();
  int? _offset;
  int _lastAdjustment = 0;
  int _queuedBytes = 0;
  int get depth => _queue.length;
  int get queuedBytes => _queuedBytes;

  void clear() {
    _offset = null;
    _queue.clear();
    _queuedBytes = 0;
  }

  /// Returns false if the backlog is no longer suitable for live playback.
  bool add(Uint8List bytes, int timestamp, int now) {
    final observed = now - timestamp;
    // Track the least delayed samples. Permit one millisecond per second
    // of positive clock drift without stretching a single Wi-Fi burst.
    if (_offset == null || observed < _offset! || observed - _offset! > 120) {
      _offset = observed;
      _lastAdjustment = now;
    } else if (now - _lastAdjustment >= 1000 && observed > _offset!) {
      _offset = _offset! + 1;
      _lastAdjustment = now;
    }
    var due = timestamp + _offset! + delayMs;
    if (due < now - 20) {
      _offset = observed;
      due = now + delayMs;
    }
    if (_queue.isNotEmpty && due < _queue.last.$1) due = _queue.last.$1;
    if (_queuedBytes + bytes.length > 2 * 1024 * 1024 ||
        (_queue.isNotEmpty && now - _queue.first.$1 > 120)) {
      clear();
      return false;
    }
    _queue.add((due, bytes));
    _queuedBytes += bytes.length;
    return true;
  }

  void flush(int now, void Function(Uint8List) send) {
    while (_queue.isNotEmpty && _queue.first.$1 <= now) {
      final packet = _queue.removeFirst().$2;
      _queuedBytes -= packet.length;
      send(packet);
    }
  }
}

/// Observe the actual video timeline, not audio progress or incoming bytes.
/// Restart only while authenticated data is arriving. Limit repeated attempts.
class PlaybackWatchdog {
  double? _pts;
  int _lastProgress = 0;
  int _lastBytes = 0;
  int _attempts = 0;
  int restarts = 0;
  bool get exhausted => _attempts >= 3;

  bool stalled({required int now, required double? pts, required int bytes}) {
    if (now - _lastRestart >= 60000) _attempts = 0;
    final receiving = bytes > _lastBytes;
    _lastBytes = bytes;
    if (pts != null && pts.isFinite && _pts != pts) {
      _lastProgress = now;
      _pts = pts;
      return false;
    }
    if (!receiving || now - _lastProgress < (_pts == null ? 6000 : 3000)) {
      return false;
    }
    return true;
  }

  int _lastRestart = -60000;
  void restarted(int now) {
    _lastRestart = now;
    _attempts++;
    restarts++;
    _lastProgress = now;
    _pts = null;
  }
}
