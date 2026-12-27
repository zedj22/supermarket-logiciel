// Products table configuration: which columns are visible, and the
// header-click sort cycle.
//
// The catalog table has more columns than any window can show comfortably,
// so the operator chooses. Two of the rules are structural rather than
// preferences:
//
//   * Actions is ALWAYS visible — a row without its edit/delete controls is
//     not a workable product row, so the dialog cannot uncheck it;
//   * at most 12 columns are visible at once, Actions included.
//
// This is display state only. It is stored through the app's existing
// SharedPreferences mechanism (exactly like the catalog page size), never in
// the database, and it never changes what the API returns.
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Maximum number of visible columns, the mandatory Actions column included.
const int kMaxProductTableColumns = 12;

/// Configurable columns = the 12 limit minus the always-visible Actions one.
const int kMaxProductDataColumns = kMaxProductTableColumns - 1;

/// One column of the Products table.
enum ProductColumn {
  name,
  sku,
  barcode,
  category,
  price,
  cost,
  profit,
  markup,
  wholesale,
  quantity,
  unit,
  status,
  avgCost,
  lastActivity,
  actions,
}

/// Everything the table needs to know about one column: how to label it,
/// whether it sorts (and by which validated server field), how wide it is,
/// which permission it needs, and whether it only fits a wide window.
@immutable
class ProductColumnSpec {
  const ProductColumnSpec({
    required this.column,
    required this.labelKey,
    required this.flex,
    this.numeric = false,
    this.fixedWidth = 0,
    this.sortField,
    this.wideOnly = false,
    this.requiresProductUpdate = false,
    this.requiresProductArchive = false,
    this.defaultVisible = true,
  });

  final ProductColumn column;

  /// AppStrings key — never a hardcoded label (see localization audit).
  final String labelKey;

  /// Horizontal flex for `Expanded`; ignored when [fixedWidth] > 0.
  final int flex;

  /// Figures hug the cell's end edge in both LTR and RTL.
  final bool numeric;

  /// Fixed pixel width for utility columns; 0 means "flex".
  final double fixedWidth;

  /// Server `sort_by` value when the column is sortable.
  ///
  /// Every value here is in the backend's validated allowlist
  /// (`products.py` `sort_by` pattern); `profit` is resolved server-side to
  /// `price - cost`, the same figure the cell prints.
  final String? sortField;

  /// Hidden below the wide breakpoint, exactly as before this feature.
  final bool wideOnly;

  /// Needs `product_update` (cost-like figures).
  final bool requiresProductUpdate;

  /// Needs `product_archive` OR `product_update` (the Actions column).
  final bool requiresProductArchive;

  /// Part of the shipped default layout.
  final bool defaultVisible;

  bool get isActions => column == ProductColumn.actions;
}

/// Canonical column order — also the render order and the order a saved
/// configuration is normalized into.
const List<ProductColumnSpec> kProductColumnSpecs = <ProductColumnSpec>[
  ProductColumnSpec(
    column: ProductColumn.name,
    labelKey: 'name',
    flex: 24,
    sortField: 'name',
  ),
  ProductColumnSpec(
    column: ProductColumn.sku,
    labelKey: 'sku',
    flex: 10,
    defaultVisible: false,
  ),
  ProductColumnSpec(
    column: ProductColumn.barcode,
    labelKey: 'barcode',
    flex: 13,
  ),
  ProductColumnSpec(
    column: ProductColumn.category,
    labelKey: 'category',
    flex: 11,
    wideOnly: true,
  ),
  ProductColumnSpec(
    column: ProductColumn.price,
    labelKey: 'price',
    flex: 10,
    numeric: true,
    sortField: 'price',
  ),
  ProductColumnSpec(
    column: ProductColumn.cost,
    labelKey: 'cost',
    flex: 10,
    numeric: true,
    sortField: 'cost',
    requiresProductUpdate: true,
  ),
  ProductColumnSpec(
    column: ProductColumn.profit,
    labelKey: 'profit',
    flex: 10,
    numeric: true,
    sortField: 'profit',
    wideOnly: true,
    requiresProductUpdate: true,
  ),
  ProductColumnSpec(
    column: ProductColumn.markup,
    labelKey: 'markup',
    flex: 15,
    numeric: true,
    wideOnly: true,
    requiresProductUpdate: true,
  ),
  ProductColumnSpec(
    column: ProductColumn.wholesale,
    labelKey: 'wholesale_price',
    flex: 16,
    numeric: true,
    wideOnly: true,
    requiresProductUpdate: true,
  ),
  ProductColumnSpec(
    column: ProductColumn.quantity,
    labelKey: 'quantity',
    flex: 10,
    numeric: true,
    sortField: 'quantity',
  ),
  ProductColumnSpec(
    column: ProductColumn.unit,
    labelKey: 'unit',
    flex: 8,
    wideOnly: true,
  ),
  ProductColumnSpec(
    column: ProductColumn.status,
    labelKey: 'status',
    flex: 0,
    fixedWidth: 112,
  ),
  ProductColumnSpec(
    column: ProductColumn.avgCost,
    labelKey: 'avg_cost',
    flex: 10,
    numeric: true,
    wideOnly: true,
    requiresProductUpdate: true,
    defaultVisible: false,
  ),
  ProductColumnSpec(
    column: ProductColumn.lastActivity,
    labelKey: 'last_activity',
    flex: 16,
    defaultVisible: false,
  ),
  ProductColumnSpec(
    column: ProductColumn.actions,
    labelKey: 'actions',
    flex: 0,
    fixedWidth: 96,
    requiresProductArchive: true,
  ),
];

/// The spec of [column] (the enum and this table are kept in lockstep by
/// `product_table_config_test.dart`).
ProductColumnSpec productColumnSpec(ProductColumn column) =>
    kProductColumnSpecs.firstWhere((spec) => spec.column == column);

/// Columns the CURRENT user may ever see, in canonical order.
///
/// Permissions gate whole columns exactly as they did before this feature
/// (cost/profit/markup/wholesale/avg-cost need `product_update`, Actions
/// needs `product_update` or `product_archive`), so nothing new is exposed.
List<ProductColumn> productColumnPool({
  required bool canUpdate,
  required bool canArchive,
}) =>
    <ProductColumn>[
      for (final spec in kProductColumnSpecs)
        if (spec.isActions
            ? (canUpdate || canArchive)
            : (!spec.requiresProductUpdate || canUpdate))
          spec.column,
    ];

const String _nameDefaultSort = 'name';
const String _ascending = 'asc';

/// The next state of a column-header sort click: ascending → descending →
/// the catalog's default order (no explicit sort).
@immutable
class ProductSortSelection {
  const ProductSortSelection({
    this.sortBy = _nameDefaultSort,
    this.sortOrder = _ascending,
    this.explicit = false,
  });

  /// What the table shows before the operator sorts anything.
  static const ProductSortSelection defaults = ProductSortSelection();

  final String sortBy;
  final String sortOrder;

  /// False for the untouched default order — the header shows no indicator,
  /// so "third click" really does return to the initial state.
  final bool explicit;

  bool get isDescending => sortOrder == 'desc';

  /// Whether [sortField] is the active, user-chosen sort column.
  bool showsIndicatorOn(String? sortField) =>
      explicit && sortField != null && sortField == sortBy;

  ProductSortSelection cycle(String field) {
    if (!explicit || sortBy != field) {
      return ProductSortSelection(sortBy: field, explicit: true);
    }
    if (!isDescending) {
      return ProductSortSelection(
        sortBy: field,
        sortOrder: 'desc',
        explicit: true,
      );
    }
    return defaults;
  }
}

/// The operator's column selection — always Actions-complete, always at or
/// below the 12-column ceiling.
@immutable
class ProductTableColumns {
  const ProductTableColumns(this.visible);

  /// The shipped layout: every column the wide table showed before columns
  /// became configurable, and nothing else (11 data columns + Actions).
  static const Set<ProductColumn> defaultColumns = <ProductColumn>{
    ProductColumn.name,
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
    ProductColumn.actions,
  };

  static const ProductTableColumns defaults =
      ProductTableColumns(defaultColumns);

  final Set<ProductColumn> visible;

  bool isVisible(ProductColumn column) => visible.contains(column);

  /// Actions is structural: no configuration may hide it.
  bool isLocked(ProductColumn column) => column == ProductColumn.actions;

  /// Visible data columns at or over the ceiling.
  bool get isAtLimit => visibleDataCount >= kMaxProductDataColumns;

  int get visibleDataCount =>
      visible.where((column) => column != ProductColumn.actions).length;

  /// How many of [pool]'s columns this configuration currently shows.
  int countVisibleWithin(Iterable<ProductColumn> pool) => visible
      .where(
        (column) =>
            column != ProductColumn.actions && pool.contains(column),
      )
      .length;

  bool isAtLimitWithin(Iterable<ProductColumn> pool) =>
      countVisibleWithin(pool) >= kMaxProductDataColumns;

  /// Whether [column] can still be turned ON with this selection.
  bool canEnable(ProductColumn column, Iterable<ProductColumn> pool) =>
      !isVisible(column) && !isAtLimitWithin(pool);

  /// Turn [column] on/off. Actions never changes, and a 13th column can
  /// never be selected — the toggle is simply a no-op at the ceiling.
  ProductTableColumns toggle(
    ProductColumn column, {
    Iterable<ProductColumn>? pool,
  }) {
    if (isLocked(column)) return this;
    final next = <ProductColumn>{...visible};
    if (next.remove(column)) {
      return ProductTableColumns(normalize(next));
    }
    final ceiling = pool == null
        ? isAtLimit
        : isAtLimitWithin(pool);
    if (ceiling) return this;
    next.add(column);
    return ProductTableColumns(normalize(next));
  }

  /// Select every column the user may see, up to the ceiling, Actions
  /// included. Never exceeds 12.
  ProductTableColumns selectAll(Iterable<ProductColumn> pool) {
    final data = <ProductColumn>[
      for (final spec in kProductColumnSpecs)
        if (!spec.isActions && pool.contains(spec.column)) spec.column,
    ];
    return ProductTableColumns(
      normalize(<ProductColumn>{
        ...data.take(kMaxProductDataColumns),
        ProductColumn.actions,
      }),
    );
  }

  ProductTableColumns resetToDefaults() => defaults;

  /// Storage form: canonical column names, one per entry.
  List<String> encode() => <String>[
        for (final spec in kProductColumnSpecs)
          if (visible.contains(spec.column)) spec.column.name,
      ];

  /// Restore a saved configuration, safely.
  ///
  /// Anything unusable (missing, wrong type, unknown/renamed values, an
  /// Actions-less or over-full set) degrades to a valid configuration
  /// instead of throwing or hiding a required column.
  static ProductTableColumns decode(Object? saved) {
    if (saved is! List) return defaults;
    final names = <String>[
      for (final entry in saved)
        if (entry is String) entry,
    ];
    if (names.isEmpty) return defaults;
    final columns = <ProductColumn>{};
    for (final name in names) {
      for (final spec in kProductColumnSpecs) {
        if (spec.column.name == name) columns.add(spec.column);
      }
    }
    if (columns.isEmpty) return defaults;
    return ProductTableColumns(normalize(columns));
  }

  /// Canonical order, Actions forced on, never more than the ceiling.
  static Set<ProductColumn> normalize(Iterable<ProductColumn> columns) {
    final wanted = <ProductColumn>{...columns, ProductColumn.actions};
    final ordered = <ProductColumn>[
      for (final spec in kProductColumnSpecs)
        if (wanted.contains(spec.column)) spec.column,
    ];
    final data = <ProductColumn>[
      for (final column in ordered)
        if (column != ProductColumn.actions) column,
    ];
    return <ProductColumn>{
      ...data.take(kMaxProductDataColumns),
      ProductColumn.actions,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is ProductTableColumns &&
      setEquals(other.visible, visible);

  @override
  int get hashCode => Object.hashAllUnordered(visible);
}

/// SharedPreferences key holding the selected column names.
const String kProductTableColumnsPrefsKey = 'products_table_columns';

/// Restores + persists the operator's column choice.
///
/// The provider is kept alive for the whole session (like the query state),
/// so reopening the Products page keeps the selection and a restart restores
/// it from SharedPreferences.
class ProductTableColumnsNotifier extends StateNotifier<ProductTableColumns> {
  ProductTableColumnsNotifier() : super(ProductTableColumns.defaults) {
    _restore();
  }

  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(kProductTableColumnsPrefsKey);
      if (saved == null) return;
      state = ProductTableColumns.decode(saved);
    } catch (_) {
      // No prefs backend (tests, first run) — keep the default layout.
    }
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(kProductTableColumnsPrefsKey, state.encode());
    } catch (_) {
      // No prefs backend — the choice simply is not remembered.
    }
  }

  void toggle(ProductColumn column, {Iterable<ProductColumn>? pool}) {
    final next = state.toggle(column, pool: pool);
    if (next == state) return;
    state = next;
    _persist();
  }

  void selectAll(Iterable<ProductColumn> pool) {
    final next = state.selectAll(pool);
    if (next == state) return;
    state = next;
    _persist();
  }

  void resetToDefaults() {
    final next = state.resetToDefaults();
    if (next == state) return;
    state = next;
    _persist();
  }
}

final productTableColumnsProvider =
    StateNotifierProvider<ProductTableColumnsNotifier, ProductTableColumns>(
  (ref) => ProductTableColumnsNotifier(),
);
