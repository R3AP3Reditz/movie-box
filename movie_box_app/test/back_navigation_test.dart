import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:movie_box_app/api.dart';
import 'package:movie_box_app/library.dart';
import 'package:movie_box_app/main.dart';
import 'package:movie_box_app/screens.dart';

import 'downloads_test.dart' show FakeDownloadBackend;

const detailPath = '/v1/titles/example-title';

MovieApi fakeApi() {
  final title = {
    'id': '1',
    'detail_path': 'example-title',
    'kind': 'movie',
    'title': 'Example Title',
    'has_resource': true,
  };
  return MovieApi(
    baseUrl: 'http://example.test',
    client: MockClient((request) async {
      if (request.url.path == detailPath) {
        return http.Response(
          jsonEncode({'title': title, 'seasons': [], 'dubs': [], 'cast': []}),
          200,
        );
      }
      return http.Response(
        jsonEncode({'banners': [], 'sections': []}),
        200,
      );
    }),
  );
}

Future<MovieLibrary> makeLibrary() async {
  SharedPreferences.setMockInitialValues({'server': 'http://example.test'});
  return MovieLibrary(
    await SharedPreferences.getInstance(),
    downloadBackend: FakeDownloadBackend(),
  );
}

void phoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void selectTab(WidgetTester tester, int index) {
  // ignore: avoid_dynamic_calls
  (tester.state<State<MovieBoxApp>>(find.byType(MovieBoxApp)) as dynamic)
      .selectTab(index);
}

late NavigatorState navigatorForPush;

Future<NavigatorState> launch(WidgetTester tester) async {
  phoneViewport(tester);
  final library = await makeLibrary();
  await tester.pumpWidget(MovieBoxApp(library: library));
  await tester.pumpAndSettle();
  return tester.state<NavigatorState>(find.byType(Navigator));
}

Future<void> pushDetail(
  WidgetTester tester,
  NavigatorState navigator,
  MovieApi api,
  MovieLibrary library,
) async {
  unawaited(
    navigator.push(
      MaterialPageRoute<void>(
        builder: (_) =>
            DetailScreen(api: api, library: library, path: 'example-title'),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'Android back from the Search tab that has a detail page open pops only '
    'the page',
    (tester) async {
      final navigator = await launch(tester);
      final library = await makeLibrary();
      final api = fakeApi();
      selectTab(tester, 2);
      await tester.pumpAndSettle();
      await pushDetail(tester, navigator, api, library);
      expect(find.text('Title details'), findsOneWidget);

      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();

      expect(find.text('Title details'), findsNothing);
      expect(find.byType(SearchScreen), findsOneWidget);
    },
  );

  testWidgets('Android back closes a detail page stacked on a detail page', (
    tester,
  ) async {
    final navigator = await launch(tester);
    final library = await makeLibrary();
    final api = fakeApi();
    await pushDetail(tester, navigator, api, library);
    await pushDetail(tester, navigator, api, library);

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('Title details'), findsOneWidget);

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('Title details'), findsNothing);
    expect(find.byType(HomeScreen), findsOneWidget);
  });

  testWidgets('Android back closes an open page, then returns to the Home '
      'tab, then leaves the app', (tester) async {
    final navigator = await launch(tester);
    selectTab(tester, 2);
    await tester.pumpAndSettle();
    expect(find.byType(SearchScreen), findsOneWidget);

    // Pages pushed from any tab are full screen; Back must close them before
    // the tab switch and must not quit the app.
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Catalog page')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final exited = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemNavigator.pop') exited.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('Catalog page'), findsNothing);
    expect(find.byType(SearchScreen), findsOneWidget);
    expect(exited, isEmpty);

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(exited, isEmpty);

    expect(await tester.binding.handlePopRoute(), isFalse);
    await tester.pumpAndSettle();
    expect(exited, ['SystemNavigator.pop']);
  });
}
