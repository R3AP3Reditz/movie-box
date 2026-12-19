import 'package:flutter_test/flutter_test.dart';
import 'package:movie_box_app/player.dart';

void main() {
  test('parses SRT and WebVTT timestamps and text', () {
    final captions = SrtCaptions.parse(
      'WEBVTT\r\n\r\n'
      '00:01.250 --> 00:03.500 align:center\r\n'
      '<i>Hello &amp; welcome</i>\r\n\r\n'
      '2\r\n00:01:02,100 --> 00:01:04,200\r\nNext line',
    );
    expect(captions, hasLength(2));
    expect(captions.first.start, const Duration(milliseconds: 1250));
    expect(captions.first.end, const Duration(milliseconds: 3500));
    expect(captions.first.text, 'Hello & welcome');
    expect(
      captions.last.start,
      const Duration(minutes: 1, seconds: 2, milliseconds: 100),
    );
  });
}
