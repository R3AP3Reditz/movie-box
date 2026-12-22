import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:movie_box_app/api.dart';
import 'package:movie_box_app/library.dart';
import 'package:movie_box_app/model.dart';
import 'package:movie_box_app/screens.dart';

import 'downloads_test.dart' show FakeDownloadBackend;

Map<String, dynamic> item(
  String name, {
  String kind = 'movie',
  List<String> genres = const [],
  String? year,
}) => {
  'id': name,
  'detail_path': name.toLowerCase().replaceAll(' ', '-'),
  'kind': kind,
  'title': name,
  'genres': genres,
  'release_date': year == null ? null : '$year-01-01',
  'has_resource': true,
};

void main() {
  late List<String> pages;

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    pages = [];
    SharedPreferences.setMockInitialValues({});
    final api = MovieApi(
      baseUrl: 'http://example.test',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/popular')) {
          return http.Response('[]', 200);
        }
        final page = request.url.queryParameters['page']!;
        pages.add(page);
        return http.Response(
          jsonEncode(
            page == '1'
                ? {
                    'items': [item('Solo Film', genres: ['Action'], year: '2024')],
                    'page': 1,
                    'next_page': 2,
                    'has_more': true,
                  }
                : {
                    'items': [item('Solo Show', kind: 'series', genres: ['Drama'])],
                    'page': 2,
                    'next_page': null,
                    'has_more': false,
                  },
          ),
          200,
        );
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchScreen(
            api: api,
            library: MovieLibrary(
              await SharedPreferences.getInstance(),
              downloadBackend: FakeDownloadBackend(),
            ),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'solo');
    // Settle the debounce before any tapping.
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
  }

  testWidgets('Load more appends the next page', (tester) async {
    await pump(tester);
    expect(find.text('Solo Film'), findsOneWidget);
    final b = find.widgetWithText(OutlinedButton, 'Load more');
    await tester.tap(b, warnIfMissed: true);
    await tester.pumpAndSettle();
    expect(pages, ['1', '2']);
    expect(find.text('Solo Show'), findsOneWidget);
  });

  testWidgets('Filters narrow results, auto-load, and clear', (tester) async {
    await pump(tester);
    expect(find.text('Type'), findsOneWidget);

    // Series only lives on page 2; choosing it loads that page.
    await tester.tap(find.widgetWithText(ChoiceChip, 'Series'));
    await tester.pumpAndSettle();
    expect(pages, ['1', '2']);
    expect(find.text('Solo Show'), findsOneWidget);
    expect(find.text('Solo Film'), findsNothing);

    // Genre options follow the visible type, so go back to all types first.
    await tester.tap(find.widgetWithText(ChoiceChip, 'All').first);
    await tester.pumpAndSettle();
    expect(find.text('Solo Film'), findsOneWidget);
    expect(find.text('Solo Show'), findsOneWidget);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Drama'));
    await tester.pumpAndSettle();
    expect(find.text('Solo Show'), findsOneWidget);
    expect(find.text('Solo Film'), findsNothing);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Movies'));
    await tester.pumpAndSettle();
    expect(find.text('No results match these filters.'), findsOneWidget);

    await tester.tap(find.text('Clear filters'));
    await tester.pumpAndSettle();
    expect(find.text('Solo Film'), findsOneWidget);
    expect(find.text('Solo Show'), findsOneWidget);
  });

  test('filterMatches honours every supplied value', () {
    final film = MovieTitle.fromJson(
      item('Film', genres: ['Action', 'Drama'], year: '2024'),
    );
    expect(filterMatches(film, {}), isTrue);
    expect(filterMatches(film, {'kind': 'All', 'genres': 'All'}), isTrue);
    expect(filterMatches(film, {'kind': 'movie'}), isTrue);
    expect(filterMatches(film, {'kind': 'series'}), isFalse);
    expect(filterMatches(film, {'genres': 'Drama'}), isTrue);
    expect(filterMatches(film, {'genres': 'Comedy'}), isFalse);
    expect(filterMatches(film, {'releaseDate': '2024'}), isTrue);
    expect(filterMatches(film, {'releaseDate': '2023'}), isFalse);
    final undated = MovieTitle.fromJson(item('Undated'));
    expect(filterMatches(undated, {'releaseDate': '2024'}), isFalse);
  });
}
