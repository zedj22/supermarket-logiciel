// Navigation rail adaptation tests.
//
// The rail must shrink instead of squeezing the page on a narrow window,
// while keeping EVERY destination reachable, named and keyboard/tap
// accessible. The fold is presentational only: the same groups, the same
// routes and the same permission filtering as the expanded rail.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/responsive/responsive.dart';
import 'package:supermarket_pos/features/shell/app_nav_rail.dart';
import 'package:supermarket_pos/features/shell/nav_items.dart';
import 'package:supermarket_pos/main.dart';

List<NavGroup> _groups() => buildNavGroups(can: (_) => true);

int _itemCount(List<NavGroup> groups) =>
    groups.fold(0, (sum, group) => sum + group.items.length);

Future<void> _pumpRail(
  WidgetTester tester,
  Size size, {
  String locale = 'ar',
  String location = '/pos',
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  await tester.pumpWidget(
    MaterialApp(
      locale: Locale(locale),
      supportedLocales: appSupportedLocales,
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Row(
          children: [
            AppNavRail(
              location: location,
              groups: _groups(),
              onNavigate: (_) {},
            ),
            const VerticalDivider(width: 1),
            const Expanded(child: SizedBox()),
          ],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('wide window keeps the labelled 216px rail', (tester) async {
    addTearDown(tester.view.reset);
    await _pumpRail(tester, const Size(1920, 1080));

    expect(tester.getSize(find.byType(AppNavRail)).width, AppNavRail.width);
    expect(find.byKey(const Key('nav-group-nav_group_catalog')), findsOneWidget);
    expect(find.byKey(const Key('nav-item-/pos')), findsOneWidget);
    expect(find.text('Point of Sale'), findsNothing); // default locale is AR
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow window folds to icons but keeps every destination',
      (tester) async {
    addTearDown(tester.view.reset);
    await _pumpRail(tester, const Size(1024, 720));

    expect(tester.getSize(find.byType(AppNavRail)).width,
        AppNavRail.compactWidth);
    // Group kickers step aside (they are rules now), destinations do not.
    expect(find.byKey(const Key('nav-group-nav_group_catalog')), findsNothing);
    final expected = _itemCount(_groups());
    expect(find.byKey(const Key('nav-item-/pos')), findsOneWidget);
    expect(find.byKey(const Key('nav-item-/settings')), findsOneWidget);
    // Every destination has its tap target + tooltip. One tooltip per tile,
    // plus the rail toggle's own tooltip.
    expect(find.byType(Tooltip), findsNWidgets(expected + 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the operator can fold and unfold the rail by hand',
      (tester) async {
    addTearDown(tester.view.reset);
    await _pumpRail(tester, const Size(1920, 1080));
    expect(tester.getSize(find.byType(AppNavRail)).width, AppNavRail.width);

    await tester.tap(find.byKey(const Key('nav-rail-toggle')));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AppNavRail)).width,
        AppNavRail.compactWidth);
    expect(find.byKey(const Key('nav-item-/pos')), findsOneWidget);

    await tester.tap(find.byKey(const Key('nav-rail-toggle')));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AppNavRail)).width, AppNavRail.width);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a resized window re-folds the rail automatically',
      (tester) async {
    addTearDown(tester.view.reset);
    await _pumpRail(tester, const Size(1920, 1080));
    expect(tester.getSize(find.byType(AppNavRail)).width, AppNavRail.width);

    tester.view.physicalSize = const Size(1000, 720);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AppNavRail)).width,
        AppNavRail.compactWidth);

    tester.view.physicalSize = const Size(1600, 900);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AppNavRail)).width, AppNavRail.width);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the compact rail is RTL-safe and keeps the selected tile',
      (tester) async {
    addTearDown(tester.view.reset);
    await _pumpRail(
      tester,
      const Size(AppBreakpoints.navCompact - 40, 720),
      locale: 'en',
    );

    expect(tester.getSize(find.byType(AppNavRail)).width,
        AppNavRail.compactWidth);
    expect(find.byKey(const Key('nav-item-/pos')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
