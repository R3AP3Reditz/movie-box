import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_chrome_cast/flutter_chrome_cast.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';

import 'download_probe.dart';

export 'package:flutter_chrome_cast/flutter_chrome_cast.dart'
    show GoogleCastDevice;

/// One subtitle offered to the receiver. Either a remote SRT URL with the
/// headers needed to fetch it, or already downloaded SRT text.
class CastSubtitle {
  final String label;
  final String language;
  final String? url;
  final Map<String, String> headers;
  final String? source;

  const CastSubtitle({
    required this.label,
    required this.language,
    this.url,
    this.headers = const {},
    this.source,
  });
}

class CastTrack {
  final int id;
  final String label;
  final String language;
  final Uri url;

  const CastTrack(this.id, this.label, this.language, this.url);
}

class CastMedia {
  final String token;
  final Uri video;
  final List<CastTrack> tracks;

  const CastMedia({required this.token, required this.video, required this.tracks});
}

String srtToVtt(String srt, [Duration shift = Duration.zero]) {
  final blocks = srt
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceFirst('\uFEFF', '')
      .split(RegExp(r'\n\s*\n'));
  final timing = RegExp(
    r'(?:(\d{2,}):)?(\d{2}):(\d{2})[,.](\d{3})\s*-->\s*(?:(\d{2,}):)?(\d{2}):(\d{2})[,.](\d{3})',
  );
  final out = StringBuffer('WEBVTT\n\n');
  for (final block in blocks) {
    final lines = block.trim().split('\n');
    final index = lines.indexWhere((line) => timing.hasMatch(line));
    if (index < 0 || index + 1 >= lines.length) continue;
    final match = timing.firstMatch(lines[index])!;
    Duration stamp(int at) => Duration(
      hours: int.parse(match[at] ?? '0'),
      minutes: int.parse(match[at + 1]!),
      seconds: int.parse(match[at + 2]!),
      milliseconds: int.parse(match[at + 3]!),
    );
    var start = stamp(1) + shift;
    final end = stamp(5) + shift;
    if (end <= Duration.zero) continue;
    if (start < Duration.zero) start = Duration.zero;
    final text = lines
        .skip(index + 1)
        .join('\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', ' ');
    if (text.trim().isEmpty) continue;
    out
      ..write('${_vttStamp(start)} --> ${_vttStamp(end)}\n')
      ..write('$text\n\n');
  }
  return out.toString();
}

String _vttStamp(Duration value) {
  final hours = value.inHours.toString().padLeft(2, '0');
  final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
  final millis = value.inMilliseconds.remainder(1000).toString().padLeft(3, '0');
  return '$hours:$minutes:$seconds.$millis';
}

/// Serves the selected movie and its WebVTT subtitles to the receiver from
/// this device while it is on the same Wi-Fi. The CDN answers the receiver
/// with HTTP 429 unless a browser User-Agent and a Referer are sent, and the
/// default Cast receiver cannot add request headers, so the phone proxies.
class CastServer {
  HttpServer? _server;
  String? _token;
  Uri? _video;
  Map<String, String> _headers = const {};
  File? _file;
  List<CastSubtitle> _subs = const [];
  final Map<int, String> _srtCache = {};
  Duration _shift = Duration.zero;
  int _seq = 0;

  Future<CastMedia> prepare({
    required Uri? video,
    required File? file,
    required Map<String, String> headers,
    required List<CastSubtitle> subtitles,
    required Duration shift,
  }) async {
    var server = _server;
    if (server == null) {
      server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      _server = server;
      server.listen((request) => unawaited(_handle(request)));
    }
    final ip = await _lanIp();
    if (ip == null) {
      throw StateError('Connect to Wi-Fi before casting.');
    }
    final token = '${++_seq}-${DateTime.now().millisecondsSinceEpoch}';
    _token = token;
    _video = video;
    _file = file;
    _headers = downloadRequestHeaders(headers)
      ..putIfAbsent('Referer', () => 'https://movieboxwatch.com/');
    _subs = List.of(subtitles);
    _srtCache.clear();
    _shift = shift;
    final base = Uri(scheme: 'http', host: ip, port: server.port);
    return CastMedia(
      token: token,
      video: base.replace(path: '/v/$token/video.mp4'),
      tracks: [
        for (var index = 0; index < subtitles.length; index++)
          CastTrack(
            index,
            subtitles[index].label,
            subtitles[index].language,
            base.replace(path: '/v/$token/s/$index.vtt'),
          ),
      ],
    );
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _token = null;
    _video = null;
    _file = null;
    _subs = const [];
    _srtCache.clear();
    await server?.close(force: true);
  }

  Future<String?> _lanIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final addresses = [
        for (final interface in interfaces)
          for (final address in interface.addresses)
            if (!address.isLoopback && !address.isLinkLocal) address.address,
      ];
      if (addresses.isEmpty) return null;
      // Prefer the private ranges a Chromecast can reach.
      return addresses.firstWhere(
        (address) =>
            address.startsWith('192.168.') ||
            address.startsWith('10.') ||
            RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(address),
        orElse: () => addresses.first,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final segments = request.uri.pathSegments;
      final response = request.response;
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      if (segments.length < 3 ||
          segments[0] != 'v' ||
          segments[1] != _token) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      if (segments.length == 3 && segments[2] == 'video.mp4') {
        await _videoResponse(request);
        return;
      }
      if (segments.length == 4 && segments[2] == 's' && segments[3].endsWith('.vtt')) {
        final index = int.tryParse(segments[3].split('.').first);
        if (index != null && index >= 0 && index < _subs.length) {
          await _subtitleResponse(request, index);
          return;
        }
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _videoResponse(HttpRequest request) async {
    final response = request.response;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final file = _file;
    if (file != null) {
      await _localVideo(request, file, range);
      return;
    }
    final video = _video;
    if (video == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final client = http.Client();
    try {
      final upstream = http.Request(request.method, video)
        ..headers.addAll(_headers);
      if (range != null) upstream.headers['Range'] = range;
      final fetched = await client.send(upstream);
      response.statusCode = fetched.statusCode;
      for (final name in const [
        'content-type',
        'content-length',
        'content-range',
        'accept-ranges',
        'content-encoding',
        'last-modified',
        'etag',
      ]) {
        final value = fetched.headers[name];
        if (value != null) response.headers.set(name, value);
      }
      if (request.method == 'HEAD') {
        await fetched.stream.drain<void>();
      } else {
        await response.addStream(fetched.stream);
      }
      await response.close();
    } finally {
      client.close();
    }
  }

  Future<void> _localVideo(HttpRequest request, File file, String? range) async {
    final response = request.response;
    final total = await file.length();
    var start = 0;
    var end = total - 1;
    var partial = false;
    if (range != null) {
      final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
      if (match != null) {
        final first = match.group(1) ?? '';
        final last = match.group(2) ?? '';
        if (first.isEmpty && last.isNotEmpty) {
          start = (total - int.parse(last)).clamp(0, total).toInt();
        } else {
          start = first.isEmpty ? 0 : int.parse(first);
          if (last.isNotEmpty) end = int.parse(last);
        }
        end = end.clamp(start, total - 1).toInt();
        partial = true;
      }
    }
    if (total == 0 || start >= total) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
      await response.close();
      return;
    }
    final length = end - start + 1;
    response.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
    response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentLengthHeader, '$length');
    if (partial) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
    }
    if (request.method != 'HEAD') {
      await response.addStream(file.openRead(start, end + 1));
    }
    await response.close();
  }

  Future<void> _subtitleResponse(HttpRequest request, int index) async {
    final response = request.response;
    try {
      final srt = _srtCache[index] ??= await _srt(index);
      final body = utf8.encode(srtToVtt(srt, _shift));
      response.statusCode = HttpStatus.ok;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'text/vtt; charset=utf-8',
      );
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.headers.set(HttpHeaders.accessControlAllowOriginHeader, '*');
      response.headers.set(HttpHeaders.contentLengthHeader, '${body.length}');
      if (request.method != 'HEAD') response.add(body);
      await response.close();
    } catch (_) {
      response.statusCode = HttpStatus.badGateway;
      await response.close();
    }
  }

  Future<String> _srt(int index) async {
    final sub = _subs[index];
    if (sub.source != null) return sub.source!;
    final fetched = await http.get(
      Uri.parse(sub.url!),
      headers: downloadRequestHeaders(sub.headers),
    );
    if (fetched.statusCode != 200 && fetched.statusCode != 206) {
      throw HttpException('Subtitles returned HTTP ${fetched.statusCode}.');
    }
    return utf8.decode(fetched.bodyBytes, allowMalformed: true);
  }
}

/// Entry points to the Cast SDK. The plugin only has a native implementation
/// on Android; elsewhere every method degrades to "not supported".
class CastController {
  CastController._();
  static final CastController instance = CastController._();

  final CastServer server = CastServer();
  bool _ready = false;

  bool get supported => Platform.isAndroid;

  Future<bool> ensureReady() async {
    if (!supported) return false;
    if (_ready) return true;
    try {
      _ready = await GoogleCastContext.instance
          .setSharedInstanceWithOptions(
            GoogleCastOptionsAndroid(
              appId: GoogleCastDiscoveryCriteria.kDefaultApplicationId,
            ),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      _ready = false;
    }
    return _ready;
  }

  bool get connected =>
      supported &&
      GoogleCastSessionManager.instance.connectionState ==
          GoogleCastConnectState.connected;

  String? get deviceName => connected
      ? GoogleCastSessionManager.instance.currentSession?.device?.friendlyName
      : null;

  Stream<GoogleCastSession?> get sessionStream =>
      GoogleCastSessionManager.instance.currentSessionStream;

  Stream<List<GoogleCastDevice>> get devicesStream =>
      GoogleCastDiscoveryManager.instance.devicesStream;

  Future<void> startDiscovery() async {
    try {
      await GoogleCastDiscoveryManager.instance.startDiscovery(activeScan: true);
    } catch (_) {}
  }

  Future<void> stopDiscovery() async {
    try {
      await GoogleCastDiscoveryManager.instance.stopDiscovery();
    } catch (_) {}
  }

  Future<bool> connect(GoogleCastDevice device) async {
    try {
      // The route is looked up from the MediaRouter, which drops routes when
      // discovery stops, so keep it active until the session is up.
      await startDiscovery();
      await GoogleCastSessionManager.instance.startSessionWithDevice(device);
      await sessionStream
          .firstWhere(
            (session) =>
                session?.device?.deviceID == device.deviceID &&
                session?.connectionState == GoogleCastConnectState.connected,
          )
          .timeout(const Duration(seconds: 15));
      return true;
    } catch (_) {
      return false;
    } finally {
      await stopDiscovery();
    }
  }

  Future<void> disconnect() async {
    try {
      await GoogleCastSessionManager.instance.endSessionAndStopCasting();
    } catch (_) {}
    await server.stop();
  }

  Duration get remotePosition {
    try {
      return GoogleCastRemoteMediaClient.instance.playerPosition;
    } catch (_) {
      return Duration.zero;
    }
  }

  Future<void> load({
    required CastMedia media,
    required String contentId,
    required String title,
    required Duration? duration,
    required Duration position,
    required double playbackRate,
    int? activeTrack,
  }) async {
    await GoogleCastRemoteMediaClient.instance.loadMedia(
      GoogleCastMediaInformation(
        contentId: contentId,
        streamType: CastMediaStreamType.buffered,
        contentType: 'video/mp4',
        contentUrl: media.video,
        duration: duration,
        metadata: GoogleCastMovieMediaMetadata(title: title),
        tracks: [
          for (final track in media.tracks)
            GoogleCastMediaTrack(
              trackId: track.id,
              type: TrackType.text,
              subtype: TextTrackType.subtitles,
              trackContentId: track.url.toString(),
              trackContentType: 'text/vtt',
              name: track.label,
              language: Rfc5646Language.fromMap(track.language),
            ),
        ],
      ),
      autoPlay: true,
      playPosition: position,
      playbackRate: playbackRate,
      activeTrackIds: activeTrack == null ? null : [activeTrack],
    );
  }
}

Future<GoogleCastDevice?> showCastDevices(BuildContext context) {
  return showModalBottomSheet<GoogleCastDevice>(
    context: context,
    builder: (_) => const _CastSheet(),
  );
}

class _CastSheet extends StatefulWidget {
  const _CastSheet();

  @override
  State<_CastSheet> createState() => _CastSheetState();
}

class _CastSheetState extends State<_CastSheet> {
  @override
  void initState() {
    super.initState();
    unawaited(_begin());
  }

  Future<void> _begin() async {
    try {
      final status = await Permission.nearbyWifiDevices.status;
      if (!status.isGranted) await Permission.nearbyWifiDevices.request();
    } catch (_) {}
    await CastController.instance.startDiscovery();
  }

  @override
  void dispose() {
    unawaited(CastController.instance.stopDiscovery());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cast = CastController.instance;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const ListTile(
            leading: Icon(Icons.cast),
            title: Text('Cast to a device'),
            subtitle: Text('Pick a TV or Chromecast on your Wi-Fi.'),
          ),
          StreamBuilder<GoogleCastSession?>(
            stream: cast.sessionStream,
            builder: (context, snapshot) {
              final session = snapshot.data;
              if (session?.connectionState != GoogleCastConnectState.connected) {
                return const SizedBox.shrink();
              }
              return ListTile(
                leading: const Icon(Icons.cast_connected),
                title: Text(session?.device?.friendlyName ?? 'Connected'),
                subtitle: const Text('Connected'),
                trailing: TextButton(
                  onPressed: () async {
                    await cast.disconnect();
                    if (context.mounted) Navigator.pop(context);
                  },
                  child: const Text('Stop casting'),
                ),
              );
            },
          ),
          const Divider(height: 1),
          Flexible(
            child: StreamBuilder<List<GoogleCastDevice>>(
              stream: cast.devicesStream,
              initialData: const [],
              builder: (context, snapshot) {
                final devices = snapshot.data ?? const [];
                if (devices.isEmpty) {
                  return const Padding(
                    padding: EdgeInsets.symmetric(
                      vertical: 28,
                      horizontal: 16,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        SizedBox(width: 12),
                        Flexible(
                          child: Text('Looking for devices on your Wi-Fi…'),
                        ),
                      ],
                    ),
                  );
                }
                return ListView(
                  shrinkWrap: true,
                  children: [
                    for (final device in devices)
                      ListTile(
                        leading: const Icon(Icons.tv),
                        title: Text(device.friendlyName),
                        subtitle: (device.modelName ?? '').isEmpty
                            ? null
                            : Text(device.modelName!),
                        onTap: () => Navigator.pop(context, device),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
