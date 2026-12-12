import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'protocol.dart';
import 'lan.dart';
import 'certificate_trust.dart';
import 'certificate_dialog.dart';
import 'session.dart';
import 'room_chat.dart';
import 'pirate_masthead.dart';
import 'abordage/encoder.dart';
import 'package:media_kit_video/media_kit_video.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const TavernApp());
}

const gold = Color(0xffe5b866);

class TavernApp extends StatelessWidget {
  const TavernApp({super.key, this.initialHostMode});
  final bool? initialHostMode;
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Пиратский трактир',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: const Color(0xff171412),
      colorScheme: ColorScheme.fromSeed(
        seedColor: gold,
        brightness: Brightness.dark,
        primary: gold,
        surface: const Color(0xff282018),
      ),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
        filled: true,
      ),
      useMaterial3: true,
    ),
    home: TavernHome(initialHostMode: initialHostMode),
  );
}

class TavernHome extends StatefulWidget {
  const TavernHome({super.key, this.initialHostMode});
  final bool? initialHostMode;
  @override
  State<TavernHome> createState() => _TavernHomeState();
}

class _TavernHomeState extends State<TavernHome> with WidgetsBindingObserver {
  final session = TavernSession();
  final server = TextEditingController();
  final invite = TextEditingController();
  final group = TextEditingController(text: defaultLanGroup);
  final port = TextEditingController(text: '$defaultLanPort');
  bool local = true, multicast = false;
  Map<String, String> adapters = {};
  String? sendOn, receiveOn;
  bool get lanMode => hostMode
      ? local
      : !invite.text.trim().toLowerCase().startsWith('https://');
  final code = TextEditingController();
  late bool hostMode =
      widget.initialHostMode ??
      (defaultTargetPlatform == TargetPlatform.windows);
  bool working = false;
  int height = 1080, fps = 120, bitrate = 35;
  int get captureFps =>
      local ? (fps > 120 ? 120 : fps) : (fps == 90 ? 60 : fps);
  String codec = 'auto';
  bool keepResolution = true, fullQuality = true, preview = false;
  String? audioSourceId = '0';
  final chatText = TextEditingController();
  bool showChat = false;
  List<DesktopCapturerSource> sources = [];
  DesktopCapturerSource? source;
  final Map<String, String> certificates = {};
  final Map<String, String> certificatePins = {};
  bool get locked => working || session.busy || session.connected;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    session.addListener(_update);
    session.chat.addListener(_update);
    unawaited(_load());
    unawaited(_refreshAdapters());
  }

  void _update() {
    if (mounted) setState(() {});
  }

  Future<void> _refreshAdapters() async {
    try {
      final addresses = await lanInterfaces();
      if (!mounted || locked) return;
      setState(() {
        adapters = addresses;
        if (!addresses.containsKey(sendOn)) sendOn = addresses.keys.firstOrNull;
        if (!addresses.containsKey(receiveOn)) receiveOn = null;
      });
    } catch (_) {
      _message('Не удалось получить список сетевых адаптеров.');
    }
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    server.text = prefs.getString('server') ?? '';
    final savedCapture = prefs.getString('captureSettings');
    if (savedCapture != null) {
      try {
        final saved = jsonDecode(savedCapture) as Map<String, dynamic>;
        if (captureHeights.contains(saved['height'])) {
          height = saved['height'] as int;
        }
        if (captureFrameRates.contains(saved['fps']) ||
            lanFrameRates.contains(saved['fps'])) {
          fps = saved['fps'] as int;
        }
        if (captureBitrates.contains(saved['mbps'])) {
          bitrate = saved['mbps'] as int;
        }
        if (encoderLabels.containsKey(saved['codec'])) {
          codec = saved['codec'] as String;
        }
      } catch (_) {
        /* Keep portable defaults for invalid local settings. */
      }
    }
    final saved = prefs.getString('trustedCaByOrigin');
    if (saved != null) {
      try {
        certificates.addAll(Map<String, String>.from(jsonDecode(saved) as Map));
      } catch (_) {
        /* Ignore corrupt local preferences. */
      }
    }
    final savedPins = prefs.getString('trustedCertificatePinsByOrigin');
    if (savedPins != null) {
      try {
        final pins = Map<String, String>.from(jsonDecode(savedPins) as Map);
        certificatePins.addAll(
          Map.fromEntries(
            pins.entries.where(
              (e) => RegExp(
                r'^(?:[A-F0-9]{2}:){31}[A-F0-9]{2}$',
              ).hasMatch(e.value),
            ),
          ),
        );
      } catch (_) {
        /* Ignore malformed local preferences. */
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) session.inBackground = true;
    if (state == AppLifecycleState.resumed) session.inBackground = false;
    // Do not leave a capture session running after the app is detached.
    if (state == AppLifecycleState.detached) unawaited(session.stop());
  }

  Uri _endpoint() => hostMode
      ? serverOrigin(server.text)
      : RoomInvite.parse(invite.text).server;
  Uint8List? _ca(Uri origin) => certificates[origin.origin] == null
      ? null
      : base64Decode(certificates[origin.origin]!);
  void _message(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _importCa() async {
    try {
      final endpoint = _endpoint();
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['crt', 'pem'],
        withData: true,
      );
      if (picked == null) return;
      final bytes = picked.files.single.bytes;
      if (bytes == null) {
        throw const FormatException('Не удалось прочитать файл сертификата.');
      }
      final fingerprint = certificateFingerprint(bytes);
      if (!mounted) return;
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Доверять сертификатам этого CA?'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Только для подключения к ${endpoint.origin}. Сверьте SHA-256 с владельцем сервера. Импортируйте root.crt, не ключ CA.',
                ),
                const SizedBox(height: 16),
                SelectableText(fingerprint),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Доверять'),
            ),
          ],
        ),
      );
      if (accepted != true) return;
      certificates[endpoint.origin] = base64Encode(bytes);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('trustedCaByOrigin', jsonEncode(certificates));
      _update();
      _message('Корневой сертификат сохранён для ${endpoint.origin}.');
    } catch (e) {
      _message(e.toString());
    }
  }

  Future<CertificateAcceptance> _confirmCertificate(
    ServerCertificate certificate,
  ) async {
    if (!mounted) return CertificateAcceptance.reject;
    return confirmServerCertificate(context, certificate);
  }

  Future<void> _rememberCertificate(ServerCertificate certificate) async {
    certificatePins[certificate.origin.origin] = certificate.fingerprint;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(
        'trustedCertificatePinsByOrigin',
        jsonEncode(certificatePins),
      )) {
        throw StateError('Не удалось записать настройки.');
      }
    } catch (_) {
      _message(
        'Сертификат запомнен только до закрытия приложения: не удалось сохранить настройки.',
      );
    }
  }

  Future<void> _forgetTrust() async {
    try {
      final origin = _endpoint().origin;
      certificates.remove(origin);
      certificatePins.remove(origin);
      final prefs = await SharedPreferences.getInstance();
      final caSaved = await prefs.setString(
        'trustedCaByOrigin',
        jsonEncode(certificates),
      );
      final pinSaved = await prefs.setString(
        'trustedCertificatePinsByOrigin',
        jsonEncode(certificatePins),
      );
      if (!caSaved || !pinSaved) {
        throw StateError('Не удалось полностью удалить сохранённое доверие.');
      }
      _update();
      _message('Доверие к CA и сертификату этого сервера удалено.');
    } catch (e) {
      _message(e.toString());
    }
  }

  Future<void> _refreshSources() async {
    setState(() => working = true);
    try {
      // The legacy WebRTC list also contains numeric monitor IDs. Those
      // are not HWNDs, so never offer them to the gdigrab window encoder.
      final list = (await session.sources())
          .where(
            (s) =>
                s.id.startsWith('dxgi:') ||
                (s.type == SourceType.Window && (int.tryParse(s.id) ?? 0) > 0),
          )
          .toList();
      if (mounted) {
        setState(() {
          sources = list;
          source = source == null
              ? list.firstOrNull
              : list.where((s) => s.id == source!.id).firstOrNull;
          if (audioSourceId != null &&
              audioSourceId != '0' &&
              !list.any(
                (s) => s.type == SourceType.Window && s.id == audioSourceId,
              )) {
            audioSourceId = null;
          }
        });
      }
    } catch (e) {
      _message('Не удалось получить экраны: $e');
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> _start() async {
    setState(() => working = true);
    try {
      final route = hostMode && local
          ? LanRoute(
              sendOn ?? '',
              lanPort(int.tryParse(port.text.trim())),
              group: multicast ? group.text.trim() : null,
            )
          : null;
      final invitation = hostMode
          ? null
          : lanMode
          ? LanInvite.parse(invite.text)
          : RoomInvite.parse(invite.text);
      final endpoint = route != null
          ? Uri(scheme: 'https', host: route.host, port: route.port)
          : invitation?.server ?? serverOrigin(server.text);
      validateRoomCode(code.text);
      if (hostMode && source == null) {
        throw const FormatException('Выберите экран или окно.');
      }
      if (!lanMode) {
        await (await SharedPreferences.getInstance()).setString(
          'server',
          endpoint.origin,
        );
      }
      if (hostMode) {
        await (await SharedPreferences.getInstance()).setString(
          'captureSettings',
          jsonEncode({
            'height': height,
            'fps': fps,
            'mbps': bitrate,
            'codec': codec,
          }),
        );
        await session.host(
          endpoint,
          code.text,
          source!,
          CaptureProfile(
            height: height,
            fps: captureFps,
            mbps: bitrate,
            codec: codec,
            keepResolution: keepResolution,
            fullQuality: fullQuality,
          ),
          local ? null : _ca(endpoint),
          lan: route,
          audioSourceId: audioSourceId,
          preview: preview,
          certificatePin: certificatePins[endpoint.origin],
          confirmCertificate: _confirmCertificate,
          onCertificateRemembered: _rememberCertificate,
        );
      } else {
        await session.watch(
          invitation!,
          code.text,
          lanMode ? null : _ca(endpoint),
          receiveOn: receiveOn,
          certificatePin: certificatePins[endpoint.origin],
          confirmCertificate: _confirmCertificate,
          onCertificateRemembered: _rememberCertificate,
        );
      }
    } catch (e) {
      _message(e.toString());
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> _copy(String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    _message('Скопировано.');
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    session.removeListener(_update);
    session.chat.removeListener(_update);
    chatText.dispose();
    unawaited(session.shutdown());
    server.dispose();
    invite.dispose();
    group.dispose();
    port.dispose();
    code.dispose();
    super.dispose();
  }

  Widget _choice<T>(
    String label,
    T value,
    List<T> values,
    ValueChanged<T> changed, {
    String Function(T)? format,
  }) => SizedBox(
    width: 175,
    child: DropdownButtonFormField<T>(
      key: ValueKey('$label:${values.join(',')}'),
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: values
          .map(
            (v) => DropdownMenuItem(
              value: v,
              child: Text(
                format?.call(v) ?? '$v',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          )
          .toList(),
      onChanged: locked
          ? null
          : (v) {
              if (v != null) setState(() => changed(v));
            },
    ),
  );

  Widget _profileButton(int lines, int rate, int mbps) {
    final selected = height == lines && captureFps == rate && bitrate == mbps;
    return ChoiceChip(
      label: Text('${lines}p · $rate FPS'),
      selected: selected,
      onSelected: locked
          ? null
          : (_) => setState(() {
              height = lines;
              fps = rate;
              bitrate = mbps;
            }),
    );
  }

  Widget _adapter() {
    final value = hostMode ? sendOn : receiveOn;
    return Row(
      children: [
        Expanded(
          child: DropdownButtonFormField<String>(
            key: ValueKey('adapter-$hostMode-$value'),
            isExpanded: true,
            initialValue: value ?? (hostMode ? null : ''),
            decoration: InputDecoration(
              labelText: hostMode
                  ? 'Сетевой адаптер капитана'
                  : 'Адаптер для multicast',
              hintText: 'Нет локального IPv4',
            ),
            items: [
              if (!hostMode)
                const DropdownMenuItem(value: '', child: Text('Автоматически')),
              for (final entry in adapters.entries)
                DropdownMenuItem(
                  value: entry.key,
                  child: Text(entry.value, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: locked
                ? null
                : (ip) => setState(() {
                    if (hostMode) {
                      sendOn = ip;
                    } else {
                      receiveOn = ip == '' ? null : ip;
                    }
                  }),
          ),
        ),
        IconButton(
          tooltip: 'Обновить адаптеры',
          onPressed: locked ? null : _refreshAdapters,
          icon: const Icon(Icons.refresh),
        ),
      ],
    );
  }

  Widget _sessionStatus() {
    if (!session.busy &&
        !session.connected &&
        session.status == 'Добро пожаловать на борт.' &&
        session.warning.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        children: [
          const Icon(Icons.anchor, color: gold, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: SelectableText(
              session.status,
              style: const TextStyle(color: gold),
            ),
          ),
          if (session.warning.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.info_outline, color: Colors.orangeAccent),
              tooltip: 'Подробности подключения',
              onPressed: () => _message(session.warning),
            ),
        ],
      ),
    );
  }

  Widget _chatPanel() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text('Чат команды · ${session.chat.members.length} на борту'),
        value: showChat,
        onChanged: (v) => setState(() => showChat = v),
      ),
      if (!session.chat.supported)
        const Text(
          RoomChat.updateServerMessage,
          style: TextStyle(color: Colors.orangeAccent),
        ),
      if (showChat) ...[
        SizedBox(
          height: 180,
          child: ListView(
            reverse: true,
            children: session.chat.messages.reversed
                .map(
                  (m) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: SelectableText('${m.name}: ${m.text}'),
                  ),
                )
                .toList(),
          ),
        ),
        TextField(
          controller: chatText,
          enabled: session.chat.supported,
          maxLength: 2000,
          decoration: InputDecoration(
            labelText: 'Сообщение команде',
            suffixIcon: IconButton(
              icon: const Icon(Icons.send),
              onPressed: session.chat.supported ? _sendChat : null,
            ),
          ),
          onSubmitted: (_) => _sendChat(),
        ),
      ],
      Wrap(
        spacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: !session.chat.supported || session.chat.busy
                ? null
                : () => session.chat.toggleVoice(),
            icon: Icon(session.chat.enabled ? Icons.call_end : Icons.mic),
            label: Text(
              session.chat.enabled
                  ? 'Выйти из голосового чата'
                  : 'Войти в голосовой чат',
            ),
          ),
          if (session.chat.enabled)
            OutlinedButton.icon(
              onPressed: session.chat.toggleMute,
              icon: Icon(session.chat.muted ? Icons.mic_off : Icons.mic),
              label: Text(
                session.chat.muted ? 'Включить микрофон' : 'Выключить микрофон',
              ),
            ),
        ],
      ),
      if (session.chat.error.isNotEmpty)
        Text(
          session.chat.error,
          style: const TextStyle(color: Colors.orangeAccent),
        ),
    ],
  );
  void _sendChat() {
    if (session.chat.post(chatText.text)) chatText.clear();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('🏴‍☠️ Пиратский трактир'),
      backgroundColor: const Color(0xff211b16),
    ),
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1100),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  PirateMasthead(captain: hostMode),
                  _sessionStatus(),
                  if (defaultTargetPlatform == TargetPlatform.windows) ...[
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment(
                          value: true,
                          label: Text('Капитан'),
                          icon: Icon(Icons.screen_share),
                        ),
                        ButtonSegment(
                          value: false,
                          label: Text('Зритель'),
                          icon: Icon(Icons.live_tv),
                        ),
                      ],
                      selected: {hostMode},
                      onSelectionChanged: locked
                          ? null
                          : (value) => setState(() => hostMode = value.first),
                    ),
                    const SizedBox(height: 20),
                  ],
                  if (hostMode) ...[
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment(
                          value: true,
                          label: Text('Локальная сеть'),
                          icon: Icon(Icons.lan_outlined),
                        ),
                        ButtonSegment(
                          value: false,
                          label: Text('Сервер'),
                          icon: Icon(Icons.cloud_outlined),
                        ),
                      ],
                      selected: {local},
                      onSelectionChanged: locked
                          ? null
                          : (v) => setState(() => local = v.first),
                    ),
                    const SizedBox(height: 16),
                  ],
                  if (hostMode && local) ...[
                    _adapter(),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      value: multicast,
                      title: Text(multicast ? 'Multicast' : 'Unicast'),
                      subtitle: Text(
                        multicast
                            ? 'Один поток для всех. Точки доступа Wi-Fi могут ограничивать скорость multicast.'
                            : 'Рекомендуется для телефона по Wi-Fi. Отдельный поток на каждый IP.',
                      ),
                      onChanged: locked
                          ? null
                          : (v) => setState(() => multicast = v),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        if (multicast) ...[
                          Expanded(
                            child: TextField(
                              controller: group,
                              enabled: !locked,
                              autocorrect: false,
                              decoration: const InputDecoration(
                                labelText: 'Multicast-группа',
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                        ],
                        SizedBox(
                          width: 144,
                          child: TextField(
                            controller: port,
                            enabled: !locked,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Порт TCP/UDP',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ] else
                    TextField(
                      key: ValueKey(hostMode),
                      controller: hostMode ? server : invite,
                      onChanged: hostMode ? null : (_) => _update(),
                      enabled: !locked,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: hostMode
                            ? 'Адрес сервера'
                            : 'Полная ссылка приглашения',
                        hintText: hostMode
                            ? 'https://ваш-сервер:8443'
                            : 'lan://… или https://…',
                      ),
                    ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: code,
                    enabled: !locked,
                    obscureText: true,
                    autocorrect: false,
                    maxLength: 64,
                    decoration: InputDecoration(
                      labelText: hostMode
                          ? 'Придумайте код комнаты'
                          : 'Код от капитана',
                      counterText: '',
                    ),
                  ),
                  if (lanMode && !hostMode)
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: const Text('Локальная сеть'),
                      leading: const Icon(Icons.lan_outlined),
                      children: [_adapter(), const SizedBox(height: 12)],
                    ),
                  if (!lanMode)
                    ExpansionTile(
                      key: const PageStorageKey('certificate-settings'),
                      tilePadding: EdgeInsets.zero,
                      title: const Text('Сертификат сервера'),
                      leading: const Icon(Icons.verified_user_outlined),
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              onPressed: locked ? null : _importCa,
                              icon: const Icon(Icons.verified_user_outlined),
                              label: const Text(
                                'Импорт root.crt для своего сервера',
                              ),
                            ),
                            TextButton(
                              onPressed: locked ? null : _forgetTrust,
                              child: const Text('Сбросить доверие'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  if (hostMode) ...[
                    const SizedBox(height: 20),
                    OutlinedButton.icon(
                      onPressed: locked ? null : _refreshSources,
                      icon: const Icon(Icons.monitor),
                      label: const Text('Найти экраны и окна'),
                    ),
                    if (sources.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      DropdownButtonFormField<DesktopCapturerSource>(
                        key: ValueKey(sources),
                        initialValue: source,
                        isExpanded: true,
                        items: sources
                            .map(
                              (s) => DropdownMenuItem(
                                value: s,
                                child: Text(
                                  s.type == SourceType.Window
                                      ? 'Окно · ${s.name}'
                                      : 'Монитор · ${s.name}',
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: locked
                            ? null
                            : (s) => setState(() => source = s),
                        decoration: const InputDecoration(
                          labelText: 'Источник изображения',
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      key: ValueKey('audio-${sources.hashCode}'),
                      initialValue: audioSourceId ?? 'none',
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'Звук для зрителей',
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: '0',
                          child: Text('Весь системный звук'),
                        ),
                        const DropdownMenuItem(
                          value: 'none',
                          child: Text('Без звука'),
                        ),
                        ...sources
                            .where((s) => s.type == SourceType.Window)
                            .map(
                              (s) => DropdownMenuItem(
                                value: s.id,
                                child: Text(
                                  'Приложение: ${s.name}',
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                      ],
                      onChanged: locked
                          ? null
                          : (v) => setState(
                              () => audioSourceId = v == 'none' ? null : v,
                            ),
                    ),
                    const SizedBox(height: 16),
                    if (local) ...[
                      const Text('Профиль для телефона'),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          _profileButton(1080, 120, 35),
                          _profileButton(1080, 60, 20),
                          _profileButton(720, 60, 12),
                        ],
                      ),
                      if (captureFps > 60)
                        Text(
                          source?.type == SourceType.Window
                              ? 'Для стабильных 120 FPS лучше выбрать монитор DXGI. Частота захвата окна зависит от Windows.'
                              : 'Для 120 FPS нужны источник и дисплей 120 Гц и аппаратное декодирование H.264 на телефоне.',
                        ),
                      const SizedBox(height: 16),
                    ],
                    Wrap(
                      key: ValueKey('profile-$height-$captureFps-$bitrate'),
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        _choice<int>(
                          'Высота, p',
                          height,
                          captureHeights,
                          (v) => height = v,
                        ),
                        _choice<int>(
                          'Частота, FPS',
                          captureFps,
                          local ? lanFrameRates : captureFrameRates,
                          (v) => fps = v,
                        ),
                        _choice<int>(
                          'Мбит/с потока',
                          bitrate,
                          captureBitrates,
                          (v) => bitrate = v,
                        ),
                        _choice<String>(
                          'Кодировщик',
                          codec,
                          encoderLabels.keys.toList(),
                          (v) => codec = v,
                          format: (v) => encoderLabels[v]!,
                        ),
                      ],
                    ),
                    ExpansionTile(
                      key: const PageStorageKey('capture-settings'),
                      tilePadding: EdgeInsets.zero,
                      title: const Text('Параметры трансляции'),
                      leading: const Icon(Icons.tune),
                      children: [
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Предпросмотр у капитана'),
                          value: preview,
                          onChanged: locked
                              ? null
                              : (v) => setState(() => preview = v),
                        ),
                      ],
                    ),
                  ],
                  if (session.connected) _chatPanel(),
                  const SizedBox(height: 20),
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: locked ? null : _start,
                        icon: Icon(
                          hostMode ? Icons.screen_share : Icons.play_arrow,
                        ),
                        label: Text(
                          hostMode
                              ? 'Поднять флаг и отчалить'
                              : 'Подняться на борт',
                        ),
                      ),
                      if (session.busy || session.connected || session.hasVideo)
                        OutlinedButton(
                          onPressed: () => session.stop('Вы отключились.'),
                          child: const Text('Отключиться'),
                        ),
                      if (working || session.busy)
                        const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                    ],
                  ),
                  if (session.invitation.isNotEmpty)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Приглашение для команды'),
                            const SizedBox(height: 8),
                            SelectableText(session.invitation),
                            TextButton.icon(
                              onPressed: () => _copy(session.invitation),
                              icon: const Icon(Icons.copy),
                              label: const Text('Копировать ссылку'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (session.hasVideo) ...[
                    const SizedBox(height: 16),
                    AspectRatio(
                      aspectRatio: 16 / 9,
                      child: ColoredBox(
                        color: Colors.black,
                        child: _StreamVideo(session: session),
                      ),
                    ),
                    if (!hostMode)
                      Wrap(
                        children: [
                          TextButton.icon(
                            onPressed: () async {
                              await Navigator.push(
                                context,
                                MaterialPageRoute<void>(
                                  builder: (_) => _Fullscreen(session: session),
                                ),
                              );
                            },
                            icon: const Icon(Icons.fullscreen),
                            label: const Text('На весь экран'),
                          ),
                          TextButton.icon(
                            onPressed: () async {
                              try {
                                await session.toggleAudio();
                              } catch (_) {
                                _message('Не удалось изменить громкость.');
                              }
                            },
                            icon: Icon(
                              session.playbackMuted
                                  ? Icons.volume_off
                                  : Icons.volume_up,
                            ),
                            label: const Text('Звук'),
                          ),
                        ],
                      ),
                  ],
                  if (session.metrics.isNotEmpty)
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: const Text('Статистика трансляции'),
                      leading: const Icon(Icons.speed),
                      children: [
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SelectableText(
                            session.metrics,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  const SizedBox(height: 24),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _Fullscreen extends StatefulWidget {
  const _Fullscreen({required this.session});
  final TavernSession session;
  @override
  State<_Fullscreen> createState() => _FullscreenState();
}

class _FullscreenState extends State<_Fullscreen> {
  @override
  void initState() {
    super.initState();
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
  }

  @override
  void dispose() {
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    body: Stack(
      children: [
        Positioned.fill(child: _StreamVideo(session: widget.session)),
        Positioned(
          top: 24,
          left: 12,
          child: IconButton.filledTonal(
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close),
          ),
        ),
      ],
    ),
  );
}

class _StreamVideo extends StatelessWidget {
  const _StreamVideo({required this.session});
  final TavernSession session;
  @override
  Widget build(BuildContext context) {
    final controller = session.abordageController;
    if (controller != null) {
      return Video(
        controller: controller,
        controls: NoVideoControls,
        resumeUponEnteringForegroundMode: true,
        fit: BoxFit.contain,
      );
    }
    return RTCVideoView(
      session.renderer,
      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
      mirror: false,
    );
  }
}
