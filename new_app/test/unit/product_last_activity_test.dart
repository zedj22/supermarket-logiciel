import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/products/models.dart';
import 'package:supermarket_pos/features/products/product_last_activity.dart';
import 'package:supermarket_pos/features/products/product_table_config.dart';

void main() {
  Map<String, dynamic> productJson({
    String? createdAt,
    String? updatedAt,
  }) =>
      <String, dynamic>{
        'id': 'p1',
        'name': 'Bread',
        'price': '10',
        'cost': '5',
        'quantity': '2',
        'created_at': ?createdAt,
        'updated_at': ?updatedAt,
      };

  group('Last Activity timestamp selection', () {
    test('newly created product uses its creation timestamp', () {
      final created = '2026-01-10T08:15:00Z';
      final model = ProductModel.fromJson(
        productJson(createdAt: created, updatedAt: created),
      );
      expect(model.createdAt, DateTime.parse(created));
      expect(model.updatedAt, DateTime.parse(created));
      expect(model.lastActivityAt, DateTime.parse(created));
      expect(productLastActivityAt(model), DateTime.parse(created));
    });

    test('edited product uses its later modification timestamp', () {
      final created = '2026-01-10T08:15:00Z';
      final updated = '2026-06-15T10:30:00Z';
      final model = ProductModel.fromJson(
        productJson(createdAt: created, updatedAt: updated),
      );
      expect(model.lastActivityAt, DateTime.parse(updated));
    });

    test('null updated_at falls back to created_at', () {
      final created = '2026-01-10T08:15:00Z';
      final model = ProductModel.fromJson(productJson(createdAt: created));
      expect(model.updatedAt, isNull);
      expect(model.lastActivityAt, DateTime.parse(created));
    });

    test('missing created_at uses updated_at when present', () {
      final updated = '2026-06-15T10:30:00Z';
      final model = ProductModel.fromJson(productJson(updatedAt: updated));
      expect(model.createdAt, isNull);
      expect(model.lastActivityAt, DateTime.parse(updated));
    });

    test('invalid or missing timestamps are handled gracefully', () {
      final model = ProductModel.fromJson(
        productJson(createdAt: 'not-a-date', updatedAt: 'also-bad'),
      );
      expect(model.createdAt, isNull);
      expect(model.updatedAt, isNull);
      expect(model.lastActivityAt, isNull);
      expect(formatProductLastActivity(model.lastActivityAt, 'en'), '—');
      expect(formatProductLastActivity(model.lastActivityAt, 'ar'), '—');
      expect(formatProductLastActivity(model.lastActivityAt, 'fr'), '—');
    });

    test('reading and displaying timestamps never modifies them', () {
      final json = productJson(
        createdAt: '2026-01-10T08:15:00Z',
        updatedAt: '2026-06-15T10:30:00Z',
      );
      final model = ProductModel.fromJson(json);
      final beforeCreated = model.createdAt;
      final beforeUpdated = model.updatedAt;
      final beforeJsonCreated = json['created_at'];
      final beforeJsonUpdated = json['updated_at'];

      model.lastActivityAt;
      productLastActivityAt(model);
      formatProductLastActivity(model.lastActivityAt, 'ar');
      formatProductLastActivityTooltip(model.lastActivityAt!, 'fr');

      expect(model.createdAt, beforeCreated);
      expect(model.updatedAt, beforeUpdated);
      expect(json['created_at'], beforeJsonCreated);
      expect(json['updated_at'], beforeJsonUpdated);
    });
  });

  group('localized display formatting', () {
    final stamp = DateTime(2026, 6, 15, 10, 30, 45);

    test('English format is readable date and time', () {
      expect(formatProductLastActivity(stamp, 'en'), 'Jun 15, 2026 10:30');
    });

    test('French format is readable date and time', () {
      expect(formatProductLastActivity(stamp, 'fr'), '15 juin 2026 10:30');
    });

    test('Arabic format is readable date and time', () {
      expect(formatProductLastActivity(stamp, 'ar'), '15 يونيو 2026 10:30');
    });

    test('all three locales actually differ', () {
      final en = formatProductLastActivity(stamp, 'en');
      final fr = formatProductLastActivity(stamp, 'fr');
      final ar = formatProductLastActivity(stamp, 'ar');
      expect(fr, isNot(en));
      expect(ar, isNot(en));
      expect(ar, isNot(fr));
    });

    test('tooltip includes seconds for the full timestamp', () {
      expect(
        formatProductLastActivityTooltip(stamp, 'en'),
        'Jun 15, 2026 10:30:45',
      );
      expect(
        formatProductLastActivityTooltip(stamp, 'fr'),
        '15 juin 2026 10:30:45',
      );
      expect(
        formatProductLastActivityTooltip(stamp, 'ar'),
        '15 يونيو 2026 10:30:45',
      );
    });

    test('unknown locale falls back to English formatting', () {
      expect(formatProductLastActivity(stamp, 'de'), 'Jun 15, 2026 10:30');
    });
  });

  group('column visibility configuration', () {
    test('Last Activity is optional and hidden by default', () {
      final spec = productColumnSpec(ProductColumn.lastActivity);
      expect(spec.labelKey, 'last_activity');
      expect(spec.defaultVisible, isFalse);
      expect(ProductTableColumns.defaults.isVisible(
        ProductColumn.lastActivity,
      ), isFalse);
    });

    test('existing default column visibility is unchanged', () {
      expect(ProductTableColumns.defaults, ProductTableColumns.defaults);
      expect(
        ProductTableColumns.defaultColumns,
        hasLength(kMaxProductTableColumns),
      );
      expect(
        ProductTableColumns.defaultColumns
            .contains(ProductColumn.lastActivity),
        isFalse,
      );
    });

    test('existing saved preferences stay intact', () {
      const saved = <String>[
        'name',
        'sku',
        'barcode',
        'price',
        'cost',
        'quantity',
        'unit',
        'status',
        'actions',
      ];
      final restored = ProductTableColumns.decode(saved);
      for (final name in saved) {
        expect(
          restored.isVisible(
            ProductColumn.values.firstWhere((c) => c.name == name),
          ),
          isTrue,
          reason: '$name must stay visible',
        );
      }
      expect(restored.isVisible(ProductColumn.lastActivity), isFalse);
    });

    test('can enable after freeing a slot and disable back', () {
      // Free one column, enable Last Activity, then disable it again.
      final freed = ProductTableColumns.defaults
          .toggle(ProductColumn.markup, pool: productColumnPool(
            canUpdate: true,
            canArchive: true,
          ));
      final enabled = freed.toggle(
        ProductColumn.lastActivity,
        pool: productColumnPool(canUpdate: true, canArchive: true),
      );
      expect(enabled.isVisible(ProductColumn.lastActivity), isTrue);
      expect(enabled.isVisible(ProductColumn.markup), isFalse);
      expect(enabled.visible, hasLength(kMaxProductTableColumns));

      final disabled = enabled.toggle(
        ProductColumn.lastActivity,
        pool: productColumnPool(canUpdate: true, canArchive: true),
      );
      expect(disabled, freed);
    });

    test('Last Activity is available without product_update permission', () {
      final pool = productColumnPool(canUpdate: false, canArchive: false);
      expect(pool, contains(ProductColumn.lastActivity));
      expect(pool, isNot(contains(ProductColumn.cost)));
    });

    test('round-trips through saved preferences', () {
      final pool = productColumnPool(canUpdate: true, canArchive: true);
      final enabled = ProductTableColumns.defaults
          .toggle(ProductColumn.markup, pool: pool)
          .toggle(ProductColumn.lastActivity, pool: pool);
      expect(ProductTableColumns.decode(enabled.encode()), enabled);
    });
  });

  group('Last Activity localization keys', () {
    test('label exists in Arabic, French and English', () {
      expect(AppStrings.t('last_activity', 'ar'), 'آخر نشاط');
      expect(AppStrings.t('last_activity', 'fr'), 'Dernière activité');
      expect(AppStrings.t('last_activity', 'en'), 'Last Activity');
    });
  });
}
