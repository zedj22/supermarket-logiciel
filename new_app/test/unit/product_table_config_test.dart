// Products table configuration — the two structural rules and persistence.
//
// These are pure-model tests: the dialog is a view over this model, so if the
// model cannot hide Actions or cannot exceed twelve columns, no UI path can.
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/features/products/product_table_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pool = <ProductColumn>[
    ProductColumn.name,
    ProductColumn.sku,
    ProductColumn.barcode,
    ProductColumn.category,
    ProductColumn.price,
    ProductColumn.cost,
    ProductColumn.profit,
    ProductColumn.markup,
    ProductColumn.wholesale,
    ProductColumn.quantity,
    ProductColumn.unit,
    ProductColumn.status,
    ProductColumn.avgCost,
    ProductColumn.lastActivity,
    ProductColumn.actions,
  ];

  group('column specs', () {
    test('the enum and the spec table are in lockstep', () {
      expect(
        kProductColumnSpecs.map((s) => s.column).toList(),
        ProductColumn.values,
      );
    });

    test('exactly one column is the Actions column', () {
      expect(kProductColumnSpecs.where((s) => s.isActions), hasLength(1));
    });

    test('sortable columns use the backend allowlist', () {
      // products.py sort_by pattern: name|barcode|price|cost|profit|
      // quantity|created_at|updated_at
      const allowed = {
        'name',
        'barcode',
        'price',
        'cost',
        'profit',
        'quantity',
        'created_at',
        'updated_at',
      };
      for (final spec in kProductColumnSpecs) {
        if (spec.sortField == null) continue;
        expect(
          allowed,
          contains(spec.sortField),
          reason: '${spec.column} would send an unvalidated sort field',
        );
      }
      // The five columns the feature requires.
      for (final column in const [
        ProductColumn.name,
        ProductColumn.price,
        ProductColumn.cost,
        ProductColumn.profit,
        ProductColumn.quantity,
      ]) {
        expect(
          productColumnSpec(column).sortField,
          isNotNull,
          reason: '$column must be sortable',
        );
      }
    });

    test('the default layout has exactly twelve columns including Actions',
        () {
      expect(
        ProductTableColumns.defaultColumns,
        hasLength(kMaxProductTableColumns),
      );
      expect(
        ProductTableColumns.defaultColumns,
        contains(ProductColumn.actions),
      );
    });

    test('at least one extra column exists, so the limit is meaningful', () {
      expect(
        ProductColumn.values.length,
        greaterThan(kMaxProductTableColumns),
      );
    });
  });

  group('Actions can never be hidden', () {
    test('toggle is a no-op', () {
      const config = ProductTableColumns.defaults;
      expect(
        config.toggle(ProductColumn.actions, pool: pool),
        same(config),
      );
    });

    test('isLocked reports it', () {
      expect(
        ProductTableColumns.defaults.isLocked(ProductColumn.actions),
        isTrue,
      );
      expect(
        ProductTableColumns.defaults.isLocked(ProductColumn.name),
        isFalse,
      );
    });

    test('select-all still shows it', () {
      expect(
        ProductTableColumns.defaults
            .selectAll(pool)
            .isVisible(ProductColumn.actions),
        isTrue,
      );
    });

    test('a saved set without Actions is repaired on load', () {
      final restored = ProductTableColumns.decode(<String>['name', 'price']);
      expect(restored.isVisible(ProductColumn.actions), isTrue);
    });
  });

  group('the twelve-column ceiling', () {
    test('the default configuration is already at the ceiling', () {
      expect(ProductTableColumns.defaults.isAtLimit, isTrue);
      expect(
        ProductTableColumns.defaults.visibleDataCount,
        kMaxProductDataColumns,
      );
    });

    test('a thirteenth column cannot be selected', () {
      final atLimit = ProductTableColumns.defaults;
      expect(atLimit.canEnable(ProductColumn.sku, pool), isFalse);
      expect(
        atLimit.toggle(ProductColumn.sku, pool: pool),
        same(atLimit),
      );
      expect(
        atLimit.toggle(ProductColumn.avgCost, pool: pool),
        same(atLimit),
      );
    });

    test('freeing a column makes room for exactly one more', () {
      final afterRemove = ProductTableColumns.defaults
          .toggle(ProductColumn.markup, pool: pool);
      expect(afterRemove.isAtLimit, isFalse);
      expect(afterRemove.canEnable(ProductColumn.sku, pool), isTrue);

      final afterAdd = afterRemove.toggle(ProductColumn.sku, pool: pool);
      expect(afterAdd.visible, hasLength(kMaxProductTableColumns));
      expect(afterAdd.isVisible(ProductColumn.sku), isTrue);
      // Back at the ceiling: nothing else fits.
      expect(afterAdd.isAtLimit, isTrue);
      expect(afterAdd.canEnable(ProductColumn.avgCost, pool), isFalse);
    });

    test('select-all respects the ceiling and the mandatory Actions column',
        () {
      final all = ProductTableColumns.defaults.selectAll(pool);
      expect(all.visible, hasLength(kMaxProductTableColumns));
      expect(all.isVisible(ProductColumn.actions), isTrue);
    });

    test('every reachable configuration stays within the limit', () {
      var config = ProductTableColumns.defaults;
      for (final column in ProductColumn.values) {
        config = config.toggle(column, pool: pool);
        config = config.toggle(column, pool: pool);
        config = config.toggle(column, pool: pool);
        expect(
          config.visible.length,
          lessThanOrEqualTo(kMaxProductTableColumns),
        );
        expect(config.isVisible(ProductColumn.actions), isTrue);
      }
    });

    test('reset returns to the shipped default layout', () {
      final changed = ProductTableColumns.defaults
          .toggle(ProductColumn.markup, pool: pool)
          .toggle(ProductColumn.sku, pool: pool);
      expect(changed, isNot(ProductTableColumns.defaults));
      expect(changed.resetToDefaults(), ProductTableColumns.defaults);
    });
  });

  group('saved configuration', () {
    test('round-trips through encode/decode', () {
      final custom = ProductTableColumns.defaults
          .toggle(ProductColumn.markup, pool: pool)
          .toggle(ProductColumn.sku, pool: pool);
      expect(ProductTableColumns.decode(custom.encode()), custom);
    });

    test('invalid payloads fall back to the default layout', () {
      for (final invalid in <Object?>[
        null,
        'not a list',
        42,
        <String>[],
        <String>['no_such_column'],
        <Object>[1, 2, 3],
      ]) {
        expect(
          ProductTableColumns.decode(invalid),
          ProductTableColumns.defaults,
          reason: 'payload $invalid must degrade safely',
        );
      }
    });

    test('unknown column names are dropped, valid ones kept', () {
      final restored = ProductTableColumns.decode(
        <String>['name', 'legacy_column', 'price', 'actions'],
      );
      expect(restored.isVisible(ProductColumn.name), isTrue);
      expect(restored.isVisible(ProductColumn.price), isTrue);
      expect(restored.isVisible(ProductColumn.category), isFalse);
    });

    test('an over-full saved list is truncated to twelve', () {
      final restored = ProductTableColumns.decode(
        <String>[for (final c in ProductColumn.values) c.name],
      );
      expect(restored.visible, hasLength(kMaxProductTableColumns));
      expect(restored.isVisible(ProductColumn.actions), isTrue);
    });
  });

  group('persistence provider', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('starts from the default layout when nothing is saved', () async {
      final notifier = ProductTableColumnsNotifier();
      await Future<void>.delayed(Duration.zero);
      expect(notifier.state, ProductTableColumns.defaults);
    });

    test('restores a saved configuration', () async {
      final saved = ProductTableColumns.defaults
          .toggle(ProductColumn.markup, pool: pool)
          .toggle(ProductColumn.sku, pool: pool);
      SharedPreferences.setMockInitialValues({
        kProductTableColumnsPrefsKey: saved.encode(),
      });
      final notifier = ProductTableColumnsNotifier();
      await Future<void>.delayed(Duration.zero);
      expect(notifier.state, saved);
    });

    test('restores safely from an invalid saved configuration', () async {
      SharedPreferences.setMockInitialValues({
        kProductTableColumnsPrefsKey: <String>['gone', 'also_gone'],
      });
      final notifier = ProductTableColumnsNotifier();
      await Future<void>.delayed(Duration.zero);
      expect(notifier.state, ProductTableColumns.defaults);
      expect(notifier.state.isVisible(ProductColumn.actions), isTrue);
    });

    test('persists a change for the next session', () async {
      final notifier = ProductTableColumnsNotifier();
      await Future<void>.delayed(Duration.zero);
      notifier.toggle(ProductColumn.markup, pool: pool);
      await Future<void>.delayed(Duration.zero);

      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getStringList(kProductTableColumnsPrefsKey);
      expect(stored, isNotNull);
      expect(stored, contains(ProductColumn.actions.name));
      expect(stored, isNot(contains(ProductColumn.markup.name)));

      final reopened = ProductTableColumnsNotifier();
      await Future<void>.delayed(Duration.zero);
      expect(reopened.state, notifier.state);
    });

    test('refuses to hide Actions through the notifier', () async {
      final notifier = ProductTableColumnsNotifier();
      await Future<void>.delayed(Duration.zero);
      notifier.toggle(ProductColumn.actions, pool: pool);
      expect(notifier.state.isVisible(ProductColumn.actions), isTrue);
    });
  });

  group('header sort cycle', () {
    test('first click ascending, second descending, third default', () {
      var sort = ProductSortSelection.defaults;
      expect(sort.explicit, isFalse);

      sort = sort.cycle('price');
      expect(sort.sortBy, 'price');
      expect(sort.sortOrder, 'asc');
      expect(sort.explicit, isTrue);
      expect(sort.showsIndicatorOn('price'), isTrue);

      sort = sort.cycle('price');
      expect(sort.sortBy, 'price');
      expect(sort.sortOrder, 'desc');
      expect(sort.isDescending, isTrue);

      sort = sort.cycle('price');
      expect(sort.explicit, isFalse);
      expect(sort.sortBy, 'name');
      expect(sort.sortOrder, 'asc');
      expect(sort.showsIndicatorOn('name'), isFalse);
    });

    test('only one column is sorted at a time', () {
      var sort = ProductSortSelection.defaults.cycle('price');
      sort = sort.cycle('quantity');
      expect(sort.sortBy, 'quantity');
      expect(sort.sortOrder, 'asc');
      expect(sort.showsIndicatorOn('price'), isFalse);
      expect(sort.showsIndicatorOn('quantity'), isTrue);
    });

    test('the default order shows no indicator', () {
      expect(
        ProductSortSelection.defaults.showsIndicatorOn('name'),
        isFalse,
      );
    });
  });
}
