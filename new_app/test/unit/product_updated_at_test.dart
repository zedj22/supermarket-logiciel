import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/features/products/models.dart';

void main() {
  group('ProductModel.updatedAt', () {
    Map<String, dynamic> base() => <String, dynamic>{
          'id': 'p1',
          'name': 'Bread',
          'price': '10',
          'cost': '5',
          'quantity': '2',
        };

    test('parses the authoritative updated_at timestamp', () {
      final model = ProductModel.fromJson(
        base()..['updated_at'] = '2026-06-15T10:30:00Z',
      );
      expect(model.updatedAt, DateTime.utc(2026, 6, 15, 10, 30));
    });

    test('missing timestamp becomes null without throwing', () {
      final model = ProductModel.fromJson(base());
      expect(model.updatedAt, isNull);
    });

    test('invalid timestamp becomes null without throwing', () {
      final model = ProductModel.fromJson(
        base()..['updated_at'] = 'not-a-date',
      );
      expect(model.updatedAt, isNull);
    });
  });
}
