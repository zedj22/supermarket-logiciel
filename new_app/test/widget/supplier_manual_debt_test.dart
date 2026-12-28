// Supplier "Add Manual Debt" UI contract.
//
// A manual debt is a payable adjustment, not a purchase: the dialog posts
// to /api/v1/suppliers/{id}/manual-debt, the supplier balance grows, and
// the entry shows up in the payables register with a "+" sign and the
// "Manual Debt" label. The existing payment dialog then works off the
// updated outstanding balance (pay-all fills 6 500 and settles to 0).
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/numeric_text.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

class FakeCredentialStorage extends SecureCredentialStorage {
  String? _token;
  List<String> _roles = [];
  List<String> _permissions = [];

  @override
  Future<bool> hasToken() async => _token != null && _token!.isNotEmpty;

  @override
  Future<String?> readToken() async => _token;

  @override
  Future<void> saveToken(String token) async => _token = token;

  @override
  Future<void> saveUserId(String userId) async {}

  @override
  Future<void> saveUserName(String name) async {}

  @override
  Future<void> saveUserRoles(List<String> roles) async => _roles = roles;

  @override
  Future<void> saveUserPermissions(List<String> permissions) async =>
      _permissions = permissions;

  @override
  Future<List<String>> readUserRoles() async => _roles;

  @override
  Future<List<String>> readUserPermissions() async => _permissions;

  @override
  Future<void> clearAll() async {
    _token = null;
    _roles = [];
    _permissions = [];
  }
}

const _loginPath = '/api/v1/auth/login';
const _suppliersPath = '/api/v1/suppliers';
const _adminScopes = ['supplier_view', 'supplier_manage'];
const _lang = 'ar'; // default app locale

const _emptyListBody = {
  'items': <Map<String, dynamic>>[],
  'total': 0,
  'page': 1,
  'page_size': 40,
  'pages': 1,
};

Map<String, dynamic> _loginBody() => {
      'access_token': 'tok-admin',
      'token_type': 'bearer',
      'expires_in': 3600,
      'user': {
        'id': '00000000-0000-0000-0000-0000000000a1',
        'full_name': 'Admin',
        'is_active': true,
        'roles': [
          {
            'name': 'admin',
            'permissions': [
              for (final s in _adminScopes)
                {'id': 'p-$s', 'scope': s, 'description': null},
            ],
          },
        ],
      },
    };

Map<String, dynamic> _supplierJson({String balance = '0.000'}) => {
      'id': 'c1',
      'name': 'North Wholesale',
      'phone': '0555111222',
      'address': null,
      'email': null,
      'contact_person': 'Sam',
      'notes': null,
      'balance': balance,
      'is_archived': false,
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    };

Map<String, dynamic> _listBody({required String balance}) => {
      'items': [_supplierJson(balance: balance)],
      'total': 1,
      'page': 1,
      'page_size': 40,
      'pages': 1,
    };

Map<String, dynamic> _ledgerEntry({
  required String id,
  required String type,
  required String amount,
  required String balanceAfter,
  String? note,
}) =>
    {
      'id': id,
      'supplier_id': 'c1',
      'entry_type': type,
      'amount': amount,
      'note': note,
      'reference_purchase_id': null,
      'invoice_number': null,
      'user_id': 'u1',
      'user_name': 'Admin',
      'entry_date': '2026-11-28T10:00:00Z',
      'created_at': '2026-11-28T10:00:00Z',
      'balance_after': balanceAfter,
    };

Map<String, dynamic> _ledgerBody(List<Map<String, dynamic>> items) => {
      'items': items,
      'total': items.length,
      'page': 1,
      'page_size': 20,
      'pages': 1,
    };

Map<String, dynamic> _manualDebtResult({
  String amount = '2000.000',
  String balance = '6500.000',
}) =>
    {
      'id': 'm1',
      'supplier_id': 'c1',
      'entry_type': 'manual_debt',
      'amount': amount,
      'balance': balance,
      'note': 'Previous unpaid balance',
      'client_request_id': 'manual-1',
      'entry_date': '2026-11-28T10:00:00Z',
      'idempotent_replay': false,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(<String, dynamic>{});
  });

  Response<dynamic> okResponse(String path, Object? data, {int? code}) =>
      Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        data: data,
        statusCode: code ?? 200,
      );

  /// Stubs supplier list/detail/ledger plus ledger commands. `posted`
  /// collects the last manual-debt payload so the request body can be
  /// asserted (amount, description, idempotency key).
  void stubRequests(
    MockDio dio, {
    required List<Map<String, dynamic>> detailSeq,
    required List<Map<String, dynamic>> ledgerSeq,
    String listBalance = '4500.000',
    Map<String, dynamic>? posted,
  }) {
    var detailCall = 0;
    var ledgerCall = 0;

    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());

    when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer(
      (invocation) async {
        final path = invocation.positionalArguments.first as String;
        if (path == _loginPath) {
          return okResponse(path, _loginBody());
        }
        if (path == '/api/v1/auth/logout-token') {
          return okResponse(path, {'message': 'logged out'});
        }
        if (path == '$_suppliersPath/c1/manual-debt') {
          final body = invocation.namedArguments[#data] as Map<String, dynamic>;
          posted
            ?..clear()
            ..addAll(body);
          return okResponse(path, _manualDebtResult(), code: 201);
        }
        if (path == '$_suppliersPath/c1/payments') {
          return okResponse(path, {
            'id': 'p1',
            'supplier_id': 'c1',
            'entry_type': 'payment',
            'amount': '6500.000',
            'balance': '0.000',
            'note': null,
            'client_request_id': null,
            'entry_date': '2026-11-28T12:00:00Z',
            'idempotent_replay': false,
          });
        }
        return okResponse(path, {'message': 'ok'});
      },
    );

    when(
      () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
    ).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path == _suppliersPath) {
        return okResponse(path, _listBody(balance: listBalance));
      }
      if (path.endsWith('/ledger')) {
        final i = ledgerCall < ledgerSeq.length - 1
            ? ledgerCall
            : ledgerSeq.length - 1;
        ledgerCall += 1;
        return okResponse(path, ledgerSeq[i]);
      }
      return okResponse(path, _emptyListBody);
    });

    when(() => dio.get(any())).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path.startsWith('$_suppliersPath/') && !path.endsWith('/ledger')) {
        final i = detailCall < detailSeq.length - 1
            ? detailCall
            : detailSeq.length - 1;
        detailCall += 1;
        return okResponse(path, detailSeq[i]);
      }
      if (path == _suppliersPath) {
        return okResponse(path, _listBody(balance: listBalance));
      }
      return okResponse(path, _emptyListBody);
    });

    when(() => dio.get('/api/v1/auth/setup/check')).thenAnswer(
      (_) async => okResponse('/api/v1/auth/setup/check', {
        'setup_needed': false,
      }),
    );
    when(() => dio.get('/api/v1/auth/login-users')).thenAnswer(
      (_) async => okResponse('/api/v1/auth/login-users', {
        'items': [
          {
            'id': '00000000-0000-0000-0000-0000000000a1',
            'full_name': 'Admin',
            'is_active': true,
            'roles': [
              {'name': 'admin'},
            ],
          },
        ],
        'total': 1,
      }),
    );
  }

  Future<ProviderContainer> pumpApp(WidgetTester tester, MockDio dio) async {
    tester.view.physicalSize = const Size(2200, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        ],
        child: const SupermarketPosApp(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Admin'));
    await tester.pumpAndSettle();
    for (final d in ['1', '2', '3', '4']) {
      await tester.tap(find.text(d));
      await tester.pump();
    }
    await tester.tap(find.byKey(const Key('login-submit-button')));
    await tester.pumpAndSettle();

    await tester.tap(find.text(AppStrings.t('suppliers', _lang)));
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );
  }

  Future<void> openSupplier(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('supplier-tile-0')));
    await tester.pumpAndSettle();
  }

  Future<void> openManualDebtDialog(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('supplier-manual-debt-button')));
    await tester.pumpAndSettle();
  }

  bool submitEnabled(WidgetTester tester) =>
      tester
          .widget<ElevatedButton>(
            find.byKey(const Key('supplier-manual-debt-submit')),
          )
          .onPressed !=
      null;

  group('Add Manual Debt dialog', () {
    testWidgets('opens from the supplier detail actions', (tester) async {
      final dio = MockDio();
      stubRequests(
        dio,
        detailSeq: [_supplierJson(balance: '4500.000')],
        ledgerSeq: [_ledgerBody([])],
      );
      await pumpApp(tester, dio);
      await openSupplier(tester);

      expect(
        find.byKey(const Key('supplier-manual-debt-button')),
        findsOneWidget,
      );
      await openManualDebtDialog(tester);

      expect(find.byKey(const Key('supplier-manual-debt-dialog')),
          findsOneWidget);
      final balance = tester
          .widget<Text>(find.byKey(const Key('supplier-manual-debt-balance')));
      expect(balance.data, contains(bidiIsolateLtr('4 500')),
          reason: 'balance=${balance.data}');

      // Transaction date defaults to today.
      final dateField = tester.widget<TextField>(
        find.byKey(const Key('supplier-manual-debt-date-field')),
      );
      final now = DateTime.now();
      final today = '${now.year.toString().padLeft(4, '0')}-'
          '${now.month.toString().padLeft(2, '0')}-'
          '${now.day.toString().padLeft(2, '0')}';
      expect(dateField.controller?.text, today);

      // Nothing submitted yet: amount + description are required.
      expect(submitEnabled(tester), isFalse);
    });

    testWidgets('requires a positive amount and a description',
        (tester) async {
      final dio = MockDio();
      stubRequests(
        dio,
        detailSeq: [_supplierJson(balance: '4500.000')],
        ledgerSeq: [_ledgerBody([])],
      );
      await pumpApp(tester, dio);
      await openSupplier(tester);
      await openManualDebtDialog(tester);

      // Zero is rejected.
      await tester.enterText(
        find.byKey(const Key('supplier-manual-debt-amount-field')),
        '0',
      );
      await tester.enterText(
        find.byKey(const Key('supplier-manual-debt-description-field')),
        'Previous unpaid balance',
      );
      await tester.pump();
      expect(submitEnabled(tester), isFalse);

      // A positive amount alone is not enough (description required).
      await tester.enterText(
        find.byKey(const Key('supplier-manual-debt-amount-field')),
        '2000',
      );
      await tester.enterText(
        find.byKey(const Key('supplier-manual-debt-description-field')),
        '   ',
      );
      await tester.pump();
      expect(submitEnabled(tester), isFalse);

      await tester.enterText(
        find.byKey(const Key('supplier-manual-debt-description-field')),
        'Previous unpaid balance',
      );
      await tester.pump();
      expect(submitEnabled(tester), isTrue);

      // Live preview of the resulting payable.
      final preview = tester.widget<Text>(
        find.byKey(const Key('supplier-manual-debt-new-balance')),
      );
      expect(preview.data, contains(bidiIsolateLtr('6 500')),
          reason: 'preview=${preview.data}');
    });

    testWidgets(
        'shows inline field errors with red borders, a warning toast and live clear',
        (tester) async {
      final dio = MockDio();
      stubRequests(
        dio,
        detailSeq: [_supplierJson(balance: '4500.000')],
        ledgerSeq: [_ledgerBody([])],
      );
      await pumpApp(tester, dio);
      await openSupplier(tester);
      await openManualDebtDialog(tester);

      final amountField = find.byKey(const Key('supplier-manual-debt-amount-field'));
      final descField =
          find.byKey(const Key('supplier-manual-debt-description-field'));

      // Zero amount -> red border + inline message (and a warning toast).
      await tester.enterText(amountField, '0');
      await tester.pump();
      expect(tester.widget<TextField>(amountField).decoration?.errorBorder,
          isNotNull);
      expect(find.text(AppStrings.t('invalid_amount', _lang)), findsWidgets);
      expect(find.byKey(const Key('app-toast-message')), findsOneWidget);

      // Blank description after touching it -> required message + red border.
      await tester.enterText(amountField, '2000');
      await tester.enterText(descField, '   ');
      await tester.pump();
      expect(
        find.descendant(
          of: descField,
          matching: find.text(
              AppStrings.t('manual_debt_description_required', _lang)),
        ),
        findsOneWidget,
      );
      expect(tester.widget<TextField>(descField).decoration?.errorBorder,
          isNotNull);
      expect(submitEnabled(tester), isFalse);

      // Correcting both clears every error and enables submit.
      await tester.enterText(descField, 'Previous unpaid balance');
      await tester.pumpAndSettle();
      expect(find.text(AppStrings.t('invalid_amount', _lang)), findsNothing);
      expect(
        find.text(AppStrings.t('manual_debt_description_required', _lang)),
        findsNothing,
      );
      expect(tester.widget<TextField>(amountField).decoration?.errorBorder,
          isNull);
      expect(tester.widget<TextField>(descField).decoration?.errorBorder,
          isNull);
      expect(submitEnabled(tester), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'posts the debt, refreshes the balance and lists it in the register',
        (tester) async {
      final posted = <String, dynamic>{};
      final dio = MockDio();
      stubRequests(
        dio,
        detailSeq: [
          _supplierJson(balance: '4500.000'),
          _supplierJson(balance: '6500.000'),
        ],
        ledgerSeq: [
          _ledgerBody([]),
          _ledgerBody([
            _ledgerEntry(
              id: 'm1',
              type: 'manual_debt',
              amount: '2000.000',
              balanceAfter: '6500.000',
              note: 'Previous unpaid balance',
            ),
            _ledgerEntry(
              id: 'e1',
              type: 'purchase',
              amount: '4500.000',
              balanceAfter: '4500.000',
            ),
          ]),
        ],
        listBalance: '6500.000',
        posted: posted,
      );
      await pumpApp(tester, dio);
      await openSupplier(tester);
      await openManualDebtDialog(tester);

      await tester.enterText(
        find.byKey(const Key('supplier-manual-debt-amount-field')),
        '2000',
      );
      await tester.enterText(
        find.byKey(const Key('supplier-manual-debt-description-field')),
        'Previous unpaid balance',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('supplier-manual-debt-submit')));
      await tester.pumpAndSettle();

      // Request payload: amount, description, idempotency key; no
      // entry_date for today's date (server default keeps ordering).
      expect(posted['amount'], '2000');
      expect(posted['note'], 'Previous unpaid balance');
      expect(posted['client_request_id'], isA<String>());
      expect((posted['client_request_id'] as String).isNotEmpty, isTrue);
      expect(posted.containsKey('entry_date'), isFalse);

      expect(find.byKey(const Key('supplier-manual-debt-success-toast')),
          findsOneWidget);

      // Balance reloaded to the new payable.
      final detail = tester
          .widget<Text>(find.byKey(const Key('supplier-detail-balance')))
          .data!;
      expect(detail.contains(bidiIsolateLtr('6 500')), isTrue,
          reason: 'detail=$detail');

      // Register: manual debt row, '+' sign and the localized label.
      final row0 = tester
          .widget<Text>(find.byKey(const Key('supplier-ledger-amount-0')))
          .data!;
      expect(row0.contains(AppStrings.t('supplier_entry_type_manual_debt', _lang)),
          isTrue,
          reason: 'row0=$row0');
      expect(row0.contains(bidiIsolateLtr('+2 000')), isTrue,
          reason: 'row0=$row0');
      final meta0 = tester
          .widget<Text>(find.byKey(const Key('supplier-ledger-meta-0')))
          .data!;
      expect(meta0.contains(bidiIsolateLtr('6 500')), isTrue,
          reason: 'meta0=$meta0');
      expect(meta0.contains('Previous unpaid balance'), isTrue,
          reason: 'meta0=$meta0');
    });

    testWidgets(
        'payment dialog works off the updated balance and can settle it',
        (tester) async {
      final dio = MockDio();
      stubRequests(
        dio,
        detailSeq: [_supplierJson(balance: '6500.000')],
        ledgerSeq: [
          _ledgerBody([
            _ledgerEntry(
              id: 'm1',
              type: 'manual_debt',
              amount: '2000.000',
              balanceAfter: '6500.000',
            ),
          ]),
        ],
        listBalance: '6500.000',
      );
      await pumpApp(tester, dio);
      await openSupplier(tester);

      await tester.tap(find.byKey(const Key('supplier-pay-button')));
      await tester.pumpAndSettle();

      final balance = tester
          .widget<Text>(find.byKey(const Key('supplier-payment-balance')));
      expect(balance.data, contains(bidiIsolateLtr('6 500')),
          reason: 'balance=${balance.data}');

      // Pay all fills the full outstanding amount (4 500 + 2 000).
      await tester.tap(find.byKey(const Key('supplier-pay-all')));
      await tester.pump();

      final amount = tester.widget<TextField>(
        find.byKey(const Key('supplier-amount-field')),
      );
      expect(amount.controller?.text, '6500');

      await tester.tap(find.byKey(const Key('supplier-pay-submit')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('supplier-payment-success-toast')),
          findsOneWidget);
    });

    testWidgets(
        'supplier payment over balance shows a keyed inline error + red border, cleared live',
        (tester) async {
      final dio = MockDio();
      stubRequests(
        dio,
        detailSeq: [_supplierJson(balance: '4500.000')],
        ledgerSeq: [_ledgerBody([])],
        listBalance: '4500.000',
      );
      await pumpApp(tester, dio);
      await openSupplier(tester);
      await tester.tap(find.byKey(const Key('supplier-pay-button')));
      await tester.pumpAndSettle();

      final amountField = find.byKey(const Key('supplier-amount-field'));
      await tester.enterText(amountField, '7000');
      await tester.pump();
      expect(find.byKey(const Key('supplier-amount-error')), findsOneWidget);
      expect(find.text(AppStrings.t('supplier_payment_exceeds', _lang)),
          findsOneWidget);
      expect(tester.widget<TextField>(amountField).decoration?.errorBorder,
          isNotNull);
      expect(
        tester.widget<ElevatedButton>(find.byKey(const Key('supplier-pay-submit')))
            .onPressed,
        isNull,
      );

      await tester.enterText(amountField, '500');
      await tester.pump();
      expect(find.byKey(const Key('supplier-amount-error')), findsNothing);
      expect(tester.widget<TextField>(amountField).decoration?.errorBorder,
          isNull);
      expect(
        tester.widget<ElevatedButton>(find.byKey(const Key('supplier-pay-submit')))
            .onPressed,
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
