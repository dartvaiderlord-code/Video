import 'dart:async';
import 'dart:io';
import 'playout.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'playback_options.dart';

class AbordagePlayback {
  AbordagePlayback() {
    MediaKit.ensureInitialized();
    player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 1024 * 1024,
        logLevel: MPVLogLevel.warn,
      ),
    );
    controller = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        // Android's auto-safe list can exclude the zero-copy H.264 path.
        hwdec: Platform.isAndroid ? 'mediacodec' : 'auto-safe',
        enableHardwareAcceleration: true,
      ),
    );
  }
  late final Player player;
  late final VideoController controller;
  StreamSubscription<String>? _errors;
  StreamSubscription<PlayerLog>? _logs;
  Timer? _firstFrame;
  bool _stopped = false, _rendered = false;
  String lastError = '';
  final _watchdog = PlaybackWatchdog();
  int get restarts => _watchdog.restarts;
  late int _port;
  bool _opened = false;
  final _statsClock = Stopwatch()..start();
  int _previousDrops = 0, _previousStatsUs = 0;
  Future<void> open(int port, void Function(String) onFailure) async {
    _port = port;
    _errors = player.stream.error.listen(_rememberError);
    _logs = player.stream.log.listen((entry) {
      if (['fatal', 'error', 'warn'].contains(entry.level) &&
          entry.text.trim().isNotEmpty) {
        _rememberError('${entry.prefix}: ${entry.text}');
      }
    });
    _firstFrame = Timer(const Duration(seconds: 12), () {
      if (!_stopped && !_rendered) {
        onFailure('Абордаж: декодер не показал кадр. $lastError');
      }
    });
    unawaited(
      controller.waitUntilFirstFrameRendered
          .then((_) {
            _rendered = true;
            _firstFrame?.cancel();
          })
          .catchError((Object error) {
            if (!_stopped) onFailure('Видеовывод Абордажа: $error');
          }),
    );
    final native = player.platform as NativePlayer;
    for (final option in abordagePlaybackOptions.entries) {
      await native.setProperty(option.key, option.value);
    }
    if (_stopped) return;
    await player.open(Media(abordagePlaybackUrl(port)));
    _opened = true;
  }

  Future<bool> recoverIfStalled(
    Map<String, String> stats,
    int bytes, {
    required void Function() resync,
    required bool muted,
  }) async {
    if (_stopped || !_opened) return false;
    final now = _statsClock.elapsedMilliseconds;
    // libmpv uses the video clock for time-pos while a video track is active.
    final pts = stats['vo-configured'] == 'yes' && player.state.width != null
        ? double.tryParse(stats['time-pos'] ?? '')
        : null;
    if (!_watchdog.stalled(now: now, pts: pts, bytes: bytes)) return false;
    if (_watchdog.exhausted) {
      throw StateError(
        'Декодер не восстановился. Попробуйте Unicast, 60 FPS или меньший битрейт. $lastError',
      );
    }
    _watchdog.restarted(now);
    _firstFrame?.cancel();
    // Reopen only the local player. Keep the WSS room, stream keys and chat.
    await player.stop();
    if (_stopped) return false;
    if (Platform.isAndroid && (restarts >= 2 || !_rendered)) {
      await (player.platform as NativePlayer).setProperty(
        'hwdec',
        'mediacodec-copy',
      );
    }
    if (_stopped) return false;
    resync();
    if (muted) await player.setVolume(0);
    if (_stopped) return false;
    await player.open(Media(abordagePlaybackUrl(_port)));
    return true;
  }

  void _rememberError(String error) {
    final text = error.trim();
    if (text.isNotEmpty) {
      lastError = text.length > 768 ? text.substring(0, 768) : text;
    }
  }

  Future<Map<String, String>> stats() async {
    final native = player.platform as NativePlayer;
    final result = <String, String>{};
    for (final name in [
      'estimated-vf-fps',
      'decoder-frame-drop-count',
      'frame-drop-count',
      'hwdec-current',
      'vo-configured',
      'time-pos',
    ]) {
      try {
        result[name] = await native.getProperty(name);
      } catch (_) {}
    }
    result['size'] =
        '${player.state.width ?? '—'}×${player.state.height ?? '—'}';
    final now = _statsClock.elapsedMicroseconds;
    final drops = int.tryParse(result['frame-drop-count'] ?? '') ?? 0;
    result['output-drops-per-second'] = _previousStatsUs == 0
        ? '—'
        : ((drops - _previousDrops).clamp(0, 1 << 32) *
                  1000000 /
                  (now - _previousStatsUs))
              .toStringAsFixed(1);
    _previousStatsUs = now;
    _previousDrops = drops;
    result['stream-fps'] =
        double.tryParse(result['estimated-vf-fps'] ?? '')?.toStringAsFixed(1) ??
        '—';
    final hw = result['hwdec-current'];
    result['decoder'] = hw == 'no'
        ? 'CPU'
        : (hw == null || hw.isEmpty ? '—' : hw);
    return result;
  }

  Future<void> stop() async {
    _stopped = true;
    _firstFrame?.cancel();
    await _errors?.cancel();
    await _logs?.cancel();
    await player.dispose();
  }
}
