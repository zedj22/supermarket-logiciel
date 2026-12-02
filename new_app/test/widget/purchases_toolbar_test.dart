// Purchases toolbar — ONE purchase creation action.
//
// Contract:
//   * the toolbar no longer offers the single-product form button
//     (`purchases-add-button`); the catalogue-first bulk invoice
//     (`purchases-bulk-button`) is the only creation action left;
//   * that remaining action is labelled exactly like a new purchase
//     (`add_purchase` → "فاتورة شراء جديدة" / "New Purchase" /
//     "Nouvel achat") — a LABEL change, not a workflow change;
//   * tapping it still opens the existing-products BULK dialog and never the
//     single-product form (the two workflows must not be cross-wired);
//   * the withdrawn button's implementation is intact: the same form still
//     opens through `showPurchaseFormDialog` (the detail dialog's edit /
//     receive path uses it too).
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/core/colors.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/permission_helpers.dart';
import 'package:supermarket_pos/features/purchases/purchase_form_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchases_providers.dart';
import 'package:supermarket_pos/features/purchases/purchases_screen.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';
import 'package:supermarket_pos/theme/app_theme.dart';

class MockDio extends Mock implements Dio {}

Map<String, dynamic> _purchaseJson(String id, String invoice) => {
      'id': id,
      'invoice_number': invoice,
      'status': 'received',
      'supplier_id': null,
      'supplier_name': null,
      'user_id': 'u-1',
      'subtotal': '1000.000',
      'discount': '0.000',
      'total': '1000.000',
      'paid': '1000.000',
      'note': null,
      'device_id': null,
      'client_request_id': null,
      'purchase_date': '2026-10-18T10:00:00Z',
      'received_at': null,
      'cancelled_at': null,
      'created_at': '2026-10-18T10:00:00Z',
      'updated_at': '2026-10-18T10:00:00Z',
      'lines': <dynamic>[],
      'idempotent_replay': false,
    };

/// Purchases answer with one row; every other collection (products,
/// suppliers, …) answers empty so the bulk dialog can open offline.
void _stub(MockDio dio) {
  Response<dynamic> ok(String path, Object? data) => Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        statusCode: 200,
        data: data,
      );

  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());

  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    if (path.contains('/purchases')) {
      return ok(path, {
        'items': [_purchaseJson('po-1', 'PO-2026-0001')],
        'total': 1,
        'page': 1,
        'page_size': 25,
        'pages': 1,
      });
    }
    return ok(path, <String, dynamic>{
      'items': <dynamic>[],
      'total': 0,
      'page': 1,
      'page_size': 25,
      'pages': 1,
    });
  });
  when(() => dio.get(any())).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    return ok(path, <String, dynamic>{
      'items': <dynamic>[],
      'total': 0,
      'page': 1,
      'page_size': 25,
      'pages': 1,
    });
  });
}

/// Hosts the Purchases screen (or a custom child) with the RBAC and
/// locale overrides the screen needs.
Future<void> _pump(
  WidgetTester tester, {
  required MockDio dio,
  AppLocale locale = AppLocale.ar,
  TextDirection direction = TextDirection.rtl,
  Size size = const Size(1366, 768),
  Widget? home,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final lang = locale.name;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        purchasesProvider
            .overrideWith((ref) => PurchasesNotifier(dio, () => lang)),
        hasPermissionProvider('purchase_view').overrideWithValue(true),
        hasPermissionProvider('purchase_create').overrideWithValue(true),
        localeProvider
            .overrideWith((_) => LocaleNotifier()..setLocale(locale)),
      ],
      child: MaterialApp(
        theme: AppTheme.dark(),
        locale: Locale(lang),
        home: Directionality(
          textDirection: direction,
          child: Scaffold(body: home ?? const PurchasesScreen()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// A bare host that can open the shut-away single-product form directly.
class _LegacyFormHost extends StatelessWidget {
  const _LegacyFormHost();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ElevatedButton(
          key: const Key('open-single-product-form'),
          onPressed: () => showPurchaseFormDialog(context),
          child: const Text('open'),
        ),
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('purchases toolbar', () {
    testWidgets(
        'offers exactly one creation action, labelled "فاتورة شراء جديدة"',
        (tester) async {
      final dio = MockDio();
      _stub(dio);
      await _pump(tester, dio: dio);

      // The single-product button is gone from this toolbar...
      expect(find.byKey(const Key('purchases-add-button')), findsNothing);
      // ...and the bulk invoice is the only one left.
      expect(find.byKey(const Key('purchases-bulk-button')), findsOneWidget);

      final label = AppStrings.t('add_purchase', 'ar');
      expect(label, 'فاتورة شراء جديدة');
      expect(
        find.descendant(
          of: find.byKey(const Key('purchases-bulk-button')),
          matching: find.text(label),
        ),
        findsOneWidget,
      );
      // One new-purchase label on the toolbar, never two.
      expect(find.text(label), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    // One test per locale: each needs a FRESH ProviderScope (a reused scope
    // keeps the first pump's locale notifier state).
    for (final locale in AppLocale.values) {
      testWidgets(
          'the remaining action is labelled for ${locale.name} '
          '(${AppStrings.t('add_purchase', locale.name)})', (tester) async {
        final dio = MockDio();
        _stub(dio);
        await _pump(
          tester,
          dio: dio,
          locale: locale,
          direction:
              locale == AppLocale.ar ? TextDirection.rtl : TextDirection.ltr,
        );

        expect(
          find.descendant(
            of: find.byKey(const Key('purchases-bulk-button')),
            matching: find.text(AppStrings.t('add_purchase', locale.name)),
          ),
          findsOneWidget,
          reason: 'the bulk button must be labelled for ${locale.name}',
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('the visible action opens the existing-products bulk workflow '
        '(never the single-product form)', (tester) async {
      final dio = MockDio();
      _stub(dio);
      await _pump(tester, dio: dio);

      await tester.tap(find.byKey(const Key('purchases-bulk-button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget,
          reason: 'the bulk purchase dialog is the wired workflow');
      expect(
        find.byKey(const Key('purchase-form-dialog')),
        findsNothing,
        reason: 'the bulk button must not open the old single-product form',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('the withdrawn button\'s implementation is still intact '
        '(the form opens directly)', (tester) async {
      final dio = MockDio();
      _stub(dio);
      await _pump(tester, dio: dio, home: const _LegacyFormHost());

      await tester.tap(find.byKey(const Key('open-single-product-form')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('purchase-form-dialog')), findsOneWidget,
          reason: 'showPurchaseFormDialog still builds its dialog');
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'the creation action is filled with the theme primary and keeps its '
        'label, icon and geometry', (tester) async {
      final dio = MockDio();
      _stub(dio);
      await _pump(tester, dio: dio);

      final finder = find.byKey(const Key('purchases-bulk-button'));
      final style = tester.widget<OutlinedButton>(finder).style!;
      final theme = AppTheme.dark();
      final primary = theme.colorScheme.primary;
      expect(primary, AppColors.darkAccent,
          reason: 'primary comes from the palette accent, not a new hue');

      // Enabled: primary fill, white label and icon.
      expect(style.backgroundColor!.resolve(<WidgetState>{}), primary);
      expect(style.foregroundColor!.resolve(<WidgetState>{}), Colors.white);
      expect(
        IconTheme.of(tester.element(find.byIcon(Icons.playlist_add))).color,
        Colors.white,
      );
      // The rim keeps the box size and takes the fill colour — no grey
      // outline left around a blue button.
      expect(style.side!.resolve(<WidgetState>{})?.color, primary);

      // Hover / pressed: exactly the overlay the theme's primary
      // (ElevatedButton) buttons paint, so ink states stay in-system.
      final primaryStyle = theme.elevatedButtonTheme.style!;
      for (final state in [WidgetState.hovered, WidgetState.pressed]) {
        expect(
          style.overlayColor!.resolve(<WidgetState>{state}),
          primaryStyle.overlayColor!.resolve(<WidgetState>{state}),
          reason: '$state overlay must match the design system',
        );
      }

      // Disabled: the same 12% fill / 38% label the app's primary buttons
      // fall back to (instead of a transparent outlined button).
      expect(
        style.backgroundColor!.resolve(<WidgetState>{WidgetState.disabled}),
        theme.colorScheme.onSurface.withValues(alpha: 0.12),
      );
      expect(
        style.foregroundColor!.resolve(<WidgetState>{WidgetState.disabled}),
        theme.colorScheme.onSurface.withValues(alpha: 0.38),
      );

      // Geometry is untouched: no padding / shape / size / text override,
      // so the outlined theme keeps deciding the box.
      expect(style.padding, isNull);
      expect(style.shape, isNull);
      expect(style.minimumSize, isNull);
      expect(style.textStyle, isNull);
      expect(
        find.descendant(of: finder, matching: find.byIcon(Icons.playlist_add)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: finder,
          matching: find.text(AppStrings.t('add_purchase', 'ar')),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
