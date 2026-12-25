import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:movie_box_app/cast.dart';

void main() {
  test('srtToVtt converts cues and applies the caption offset', () {
    final vtt = srtToVtt(
      '1\r\n00:00:01,000 --> 00:00:02,500\r\nHello <i>there</i>\r\n\r\n'
      '2\r\n00:00:05,000 --> 00:00:06,000\r\nSecond line\r\n',
      const Duration(milliseconds: 500),
    );
    expect(vtt, startsWith('WEBVTT\n\n'));
    expect(vtt, contains('00:00:01.500 --> 00:00:03.000\nHello there\n'));
    expect(vtt, contains('00:00:05.500 --> 00:00:06.500\nSecond line\n'));
  });

  test('CastServer proxies video headers and serves WebVTT subtitles', () async {
    final received = <String, String>{};
    final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    cdn.listen((request) async {
      received['ua'] = request.headers.value(HttpHeaders.userAgentHeader) ?? '';
      received['referer'] = request.headers.value('referer') ?? '';
      received['range'] = request.headers.value(HttpHeaders.rangeHeader) ?? '';
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if ((received['ua'] ?? '').isEmpty || (received['referer'] ?? '').isEmpty) {
        request.response.statusCode = 429;
        await request.response.close();
        return;
      }
      if (range != null) {
        request.response.statusCode = 206;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-9/1000',
        );
        request.response.headers.set(HttpHeaders.contentLengthHeader, '10');
        request.response.add(List.generate(10, (index) => index));
      } else {
        request.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        request.response.add(List.generate(1000, (index) => index % 256));
      }
      await request.response.close();
    });

    final server = CastServer();
    try {
      final media = await server.prepare(
        video: Uri.parse('http://127.0.0.1:${cdn.port}/video.mp4'),
        file: null,
        headers: const {'Referer': 'https://themoviebox.xyz/movies/test'},
        subtitles: const [
          CastSubtitle(
            label: 'English',
            language: 'en',
            source: '1\n00:00:01,000 --> 00:00:02,000\nHi\n',
          ),
        ],
        shift: Duration.zero,
      );
      expect(media.tracks.single.label, 'English');

      final partial = await http.get(
        media.video,
        headers: const {'Range': 'bytes=0-9'},
      );
      expect(partial.statusCode, 206);
      expect(partial.bodyBytes, List.generate(10, (index) => index));
      expect(partial.headers['content-range'], 'bytes 0-9/1000');
      expect(received['ua'], contains('Mozilla'));
      expect(received['referer'], 'https://themoviebox.xyz/movies/test');
      expect(received['range'], 'bytes=0-9');

      final vtt = await http.get(media.tracks.single.url);
      expect(vtt.statusCode, 200);
      expect(vtt.headers['content-type'], startsWith('text/vtt'));
      expect(vtt.body, contains('00:00:01.000 --> 00:00:02.000\nHi'));

      final stale = await http.get(
        Uri.parse(media.video.toString().replaceFirst(media.token, 'stale')),
      );
      expect(stale.statusCode, 404);
    } finally {
      await server.stop();
      await cdn.close(force: true);
    }
  });

  test('CastServer serves a downloaded file with range requests', () async {
    final dir = await Directory.systemTemp.createTemp('cast_test');
    final file = File('${dir.path}/movie.mp4')
      ..writeAsBytesSync(List.generate(256, (index) => index));
    final server = CastServer();
    try {
      final media = await server.prepare(
        video: null,
        file: file,
        headers: const {},
        subtitles: const [],
        shift: Duration.zero,
      );
      final full = await http.get(media.video);
      expect(full.statusCode, 200);
      expect(full.bodyBytes.length, 256);

      final range = await http.get(
        media.video,
        headers: const {'Range': 'bytes=10-19'},
      );
      expect(range.statusCode, 206);
      expect(range.headers['content-range'], 'bytes 10-19/256');
      expect(range.bodyBytes, List.generate(10, (index) => 10 + index));
    } finally {
      await server.stop();
      await dir.delete(recursive: true);
    }
  });
}
