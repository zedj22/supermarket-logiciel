# KlickPOS — Application-Wide Form Validation Audit (Phase 2 complete)

Date: 2026-12-28
Scope: Flutter desktop application (`new_app/lib`), all user-facing forms,
dialogs, sheets and inline data-entry surfaces.

This pass improves **validation feedback presentation only**. No business
rule, calculation, payload, endpoint, schema, permission, shortcut or
workflow was changed. The backend remains the final authority.

## Shared validation architecture

Used everywhere; no second framework or notification system exists.

- `new_app/lib/core/validation/form_validation.dart`
  - `FormValidationMixin<T>` — per-field error state, red-border/error-text
    decoration helper (`validatedInput`), live per-field clear
    (`clearFieldError`), single-toast summary (`showValidationToast`),
    combined handler (`handleValidationFailure`) that sets all field errors,
    shows one `AppToast.warning`, and focuses + scrolls to the first invalid
    field that has a registered focus node.
  - `validatedInput(field, decoration, {errorKey})` — optional `errorKey`
    renders the inline error as a keyed `Text` under the field so existing
    tests that look the message up by key still pass while keeping the same
    red border.
  - `localizedFieldMessage(loc, templateKey, field)` — builds a localized
    sentence from `{field}` templates in `core/strings.dart`.
- Reused existing infrastructure:
  - `AppToast` (`core/toast/app_toast.dart`) — the only toast system.
  - Theme error colour (`Theme.of(context).colorScheme.error` = `AppColors.error`)
    drives the red border in light, dark and grey themes and in RTL/LTR.
  - `AppStrings` (`core/strings.dart`) for all messages.

New localization keys (11, identical key set in `ar`, `fr`, `en`):

`validation_fix_fields`, `field_required_named`, `field_select_required`,
`field_must_be_positive`, `field_must_be_non_negative`,
`field_must_be_valid_amount`, `field_must_be_valid_number`,
`field_must_be_valid_date`, `field_date_end_after_start`, `field_too_long`,
`field_out_of_range`.

Localization parity baseline updated from 1986 → 1997 keys.

## Coverage summary

| Category | Count |
|---|---|
| Forms / dialogs / entry points discovered | 48 |
| Migrated to shared validation feedback | 28 |
| Already equivalent existing validation (documented) | 12 |
| Intentionally excluded (confirm / info / picker / search) | 8 |
| Remaining forms in the 48-entry inventory without equivalent feedback | 0 |

Counting note: the 12 equivalent entries are the 11 ◐ rows in the matrix,
with `pos_line_total_dialog` + custom-item dialog counted as two forms
(`pos_line_total_dialog.dart` and its `_CustomItemDialog`); auth
(login/setup/reauth/pin pad) and reports (export + filter tabs) are each
one grouped entry. The 8 excluded entries are the six named confirmation/
info dialogs plus picker dialogs and search dialogs. The 48 count is the
phase-1 inventory scope; excluded entries are not claimed as covered.

Shared feedback = localized warning toast where an invalid submission can
happen, red field border, localized inline message under the field, live
clear on correction. Two payment dialogs keep their submit button disabled
while invalid (existing contract); they use the shared red border + inline
message + live clear, and an invalid submission cannot occur, so they do not
raise a toast. This is an equivalent experience and is documented below.

## Form inventory

Legend: ✅ = shared field feedback (toast + red border + inline + live clear).
✅* = shared field feedback without toast (invalid submit impossible: button
disabled, existing behavior). ◐ = existing equivalent validation documented.
➖ = inspected, no required-field validation applies.

| Feature | Form / Dialog | Fields / rule reused | Status | Notes |
|---|---|---|---|---|
| Products | `product_form_dialog.dart` | name, barcode, sku, unit, category, price, cost, qty, threshold, wholesale, VAT, expiry, image, variants/units | ✅ | Per-field map, all fields, focus/scroll |
| Products | `variant_form_dialog.dart` | name required; numeric ≥ 0 when entered | ✅ | |
| Products | `selling_unit_form_dialog.dart` | name; multiplier > 0 / base = 1; price ≥ 0 | ✅ | |
| Products | `purchase_unit_form_dialog.dart` | name; multiplier > 0 | ✅ | |
| Products | `quantity_dialog.dart` | qty > 0 / expression / stock; amount > 0 / caps | ✅ | Focus: amount/qty |
| Packaging | `pack_form_dialog.dart` | name, price, components, component qty | ✅ | Index-based component errors cleared when a row is removed |
| Promotions | `promotion_form_dialog.dart` | name, type, value, products | ✅ | Products error shown under selector |
| Purchases | `purchase_form_dialog.dart` | lines, discount, paid | ✅ | Lines section error + discount/paid fields |
| Purchases | `purchase_line_dialog.dart` | product, qty, cost, selling price | ✅ | Product selector has no text field (bottom/text + toast) |
| Purchases | `purchase_return_dialog.dart` | per-line return qty | ✅ | |
| Purchases | `bulk_purchase_dialog.dart` | per-line checks, discount ≤ subtotal | ◐ | Existing own `_fieldErrors` + decoration + toast, matches shared behavior |
| Sales / POS | `payment_dialog.dart` | method-specific paid rule | ✅ | Paid field red/inline; customer/credit errors in toast + bottom line |
| Sales / POS | `customer_form_dialog.dart` | name; phone ≤ 30; ceiling valid | ✅ | Focus: name/phone/ceiling; phone message fixed to `field_too_long` |
| Sales / POS | `invoice_discount_dialog.dart` | amount/percent valid, ≤ subtotal | ✅ | |
| Sales / POS | `qty_multiplier_dialog.dart` | qty > 0, caps/stock | ✅ | |
| Sales / POS | `pos_line_total_dialog.dart` + custom item dialog | total > 0 and ≤ gross; price > 0 | ◐ | Existing red border + inline `errorText`; existing tests assert single inline message |
| Sales / POS | `return_create_dialog.dart` | per-line return qty | ✅ | |
| Sales / POS | `return_products_dialog.dart` | ≥1 product; per-line qty > 0 | ✅ | |
| Returns | `return_void_dialog.dart` | void reason required | ◐ | Existing red border + inline `errorText` |
| POS | `loyalty_discount_dialog.dart` | percent valid, > 0, ≤ 100, ≤ server cap | ✅ | **Phase 2**: keyed inline error + red border + warning toast; live clear; Confirm stays disabled while invalid |
| Customers | `debt_payment_dialog.dart` | amount > 0 and ≤ balance | ✅* | **Phase 2**: live red border + keyed inline error; button disabled while invalid (existing); no invalid submit path |
| Suppliers | `supplier_form_dialog.dart` | name; phone ≤ 30; email/contact ≤ 100 | ✅ | Focus: name/phone/email/contact; length messages fixed to `field_too_long` |
| Suppliers | `supplier_payment_dialog.dart` | amount > 0 and ≤ balance | ✅* | **Phase 2**: live red border + keyed inline error; button disabled while invalid (existing); no invalid submit path |
| Suppliers | `supplier_manual_debt_dialog.dart` | amount > 0; description required (non-blank) | ✅ | **Phase 2**: red borders + inline errors + warning toast on invalid input; live clear; button stays disabled until valid |
| Invoice clients | `invoice_client_form_dialog.dart` | name; length limits for phone/wilaya/nif/rc/ai/nis | ✅ | Length messages fixed to `field_too_long` with field labels |
| Facturation | `invoice_form_dialog.dart` | client; lines (qty/price/TVA/description) | ✅ | Section-level errors for client and lines blocks; toast summary |
| Facturation | `invoice_line_dialog.dart` | description/price/TVA for free lines; qty; discount | ✅ | |
| Expenses | `expense_form_dialog.dart` | amount > 0 (title optional) | ✅ | |
| Expenses | `expense_cancel_dialog.dart` | cancel reason | ◐ | Existing red border + inline `errorText` |
| Stock | `adjust_dialog.dart` | qty rules; reason for decrease/set; optional cost ≥ 0 | ✅ | Focus: qty/cost/reason |
| Categories | `categories_dialog.dart` | name required | ◐ | Existing red border + inline `errorText` |
| Categories | `bulk_category_dialog.dart` | selection required | ◐ | Existing red border + inline + disabled confirm |
| Users | `users_screen.dart` create-user dialog | name required; PIN 4-6 digits required; confirm PIN required and must match | ✅ | **Phase 2**: dedicated dialog state using shared mixin; focus: name/PIN/confirm; role defaults to cashier so always valid |
| Settings | `settings_screen.dart` inline fields | numeric min, required text | ◐ | Existing per-field `errorText`; no shared toast |
| Auth | `login_screen.dart`, `setup_screen.dart`, `reauth_screen.dart`, `pin_pad.dart` | PIN/username required, PIN format, confirm match | ◐ | Existing dedicated field errors (`setup_username_required`, `pin_required`, `pin_mismatch`, etc.) |
| Zakat | `zakat_screen.dart` | conditional required amount rules | ◐ | Existing field validation + errors |
| Reports | `report_export_dialog.dart`, filter tabs | date range | ◐ | Existing inline range errors |
| Product export/import | `product_transfer_dialog.dart`, `product_pdf_export_dialog.dart` | selection/export workflow | ◐ | **Phase 2 audit**: no required text field to force a field UI onto. Export has fixed format + valid dropdown scope/status (search optional). Import feedback already uses localized inline `product-transfer-error` (xlsx-only, missing file, failed preview) + existing `PosToast` errors; Apply disabled until a preview exists. The PDF export dialog has only scope/category selectors and its Export action stays disabled until a valid scope selection exists; it shows existing localized `PosToast` errors. |
| Labels | `label_print_dialog.dart` | A4 layout numeric/columns/rows; roll geometry bounds + media fit | ✅ | **Phase 2**: red border + inline message on every invalid layout field, one warning toast, focus first invalid field; legacy bottom `label-print-error` key/text kept (`validation_error` / `label_roll_fit`) |
| Confirmation / info / pickers | `bulk_delete_dialog`, `product_columns_dialog`, `price_override_dialog`, `holds_dialog`, `cash_change_dialog`, `print_preview_dialog`, product/customer/picker/search dialogs | n/a | ➖ | No required-field validation applies |

## Phase 2 defects found and corrected in the audit

- Customer, supplier and invoice-client length checks showed the field label
  (`Phone`, `Email`, `Contact`, `Wilaya`, `NIF`…) as the error text, and
  invoice-client length checks reused `field_required`. Now they use the
  localized `field_too_long` template with the field label.
- Pack form component quantity errors are index-based; removing a component
  row could leave an error attached to the wrong row. Removing a row now
  clears the stale component errors (and toast).
- `clearAllFieldErrors()` now also dismisses a stale validation toast, so a
  corrected form never leaves an old warning card on screen (found while
  testing manual debt live correction).
- Debt/supplier payment inline errors moved from a standalone bottom `Text`
  into the field decoration (keyed `debt-amount-error` / `supplier-amount-error`
  preserved). No toast is raised there because the submit button is disabled
  while invalid, so there is no invalid submission; existing tests that
  assert a single visible message continue to pass.

Corrected during the final regression audit (stale-error review only):

- Section-level `lines` errors now clear when the related rows change in
  `purchase_form_dialog` (add/edit/remove line; also clears a stale discount
  error because the subtotal changed), `invoice_form_dialog` (edit/remove
  line), `return_create_dialog` (typing a line quantity) and
  `return_products_dialog` (add/remove/step line).
- `purchase_return_dialog`: typing a line quantity also clears the section
  `lines` error; `purchase_line_dialog`: changing product clears its field
  errors, changing the unit clears a whole-quantity error, and `label_print_dialog`:
  editing a layout field clears the legacy bottom layout error.
- Conditional-rule changes now clear stale field errors: promotion type
  change clears the value error; invoice discount mode change clears the
  amount error; selling-unit base toggle clears the multiplier error;
  invoice line product/pack/variant/unit/reference changes clear the
  free-text/price errors.

## Focus / scroll coverage

`handleValidationFailure` focuses the first invalid field in a supplied
order and scrolls it into view when it sits inside a `Scrollable`
(RTL-aware via Flutter's own `Scrollable.ensureVisible`; keyboard traversal
and barcode/HID focus are untouched).

Wired:
- Product form (all fields, existing focus nodes/navigation order)
- Quantity dialog (amount / qty, mode-dependent)
- Customer form (name / phone / ceiling)
- Supplier form (name / phone / email / contact)
- Adjust dialog (qty / cost / reason)
- Users create dialog (name / PIN / confirm PIN)
- Label print dialog (A4 and roll layout fields, mode-dependent order)

Not wired and why:
- Dialogs where invalid submission cannot happen because Submit is disabled
  and errors are live (debt payment, supplier payment, manual debt, loyalty):
  focus stays on the field the user is typing in.
- Single-field or section-only forms (invoice form, invoice line, expense,
  return dialogs, purchase form/line/return, pack, promotion, variant, unit
  forms): live per-field errors are shown; no automatic focus steal is added
  to avoid changing keyboard/scanner workflows. Product form remains the
  scanner-sensitive form with full focus handling.

## Behaviour details

- **Red border**: every wired field passes through `validatedInput`, using
  `Theme.of(context).colorScheme.error` for `errorBorder` and
  `focusedErrorBorder` and sets the inline message. Light, dark and grey
  themes use the same error colour. RTL/LTR are inherited.
- **Toast**: exactly one `AppToast.warning` per invalid submission. One error
  shows that localized message; several errors show the localized
  `validation_fix_fields` summary with a bullet detail list of distinct
  messages (duplicates collapsed). Identical messages are de-duplicated by
  the existing `AppToast` service. No success toast is triggered when
  validation fails.
- **Multiple invalid fields**: all errors are collected in one pass.
- **Live clear**: each wired field calls `clearFieldError(field)` on change;
  only that field's visual error clears, and the stale warning toast is
  dismissed so it cannot cover a dialog action button. Errors are stored in
  dialog state, so closing and reopening a dialog starts clean.
- **Optional / conditional fields**: optional fields stay optional (supplier
  optional, notes, unit cost on adjust, expense title, address/phone/ceiling
  when empty, selling price when empty, columns/rows when empty, etc.).
  Conditional rules unchanged (adjust reason only for decrease/set; payment
  customer/permission only for partial/credit; free-text invoice line rules
  only for free lines; roll vs A4 layout fields only for the selected paper).

## Tests

New in Phase 1:
- `new_app/test/widget/form_validation_test.dart` — 7 tests: all localized
  keys in ar/fr/en, red border + inline + toast per locale, multiple invalid
  fields with one summary toast + focus, live field clear, Arabic RTL.
  Updated in Phase 2 to include `field_out_of_range`.

Added/extended in Phase 2:
- `users_screen_test.dart`: create-user dialog shows name + PIN + confirm
  errors together, one summary toast, PIN mismatch, live clear and toast
  dismissal.
- `supplier_manual_debt_test.dart`: manual-debt inline errors + red borders
  + warning toast + live clear + disabled/enabled submit; supplier payment
  over-balance keyed inline error + red border + live clear.
- `pos_cart_panel_test.dart`: loyalty over-cap error now also asserts red
  border + warning toast, and their disappearance after correction.
- `products_label_print_test.dart`: non-numeric layout width asserts red
  border + localized inline field message + warning toast + live clear,
  while the legacy bottom error remains.
- Existing feature widget tests cover the preserved legacy keys/messages for
  all other migrated forms (pack, promotion, expense, payment, quantity,
  returns, invoice form, client/supplier forms, adjust, etc.).

Final regression audit results (after the stale-error fixes above):
- Flutter analyzer (`flutter analyze --no-pub`): 3 issues, all pre-existing
  infos (`settings_screen.dart` curly braces x2, `receipts_bidi_test.dart`
  unnecessary import). No errors or warnings from this work.
- Focused validation and affected form/widget tests are included in the full
  suite below and pass.
- Full `flutter test`: 3797 passed, 2 skipped, 1 failed
  (`test/unit/receipts_providers_test.dart` — date-dependent range assertion,
  expects `2026-12-20` but gets today `2026-12-28`).
- Receipts failure evidence: the test file and
  `lib/features/reports/reports_providers.dart` are identical to `HEAD`
  (`git diff HEAD` is empty for both). No changed file touches reports,
  receipts, filters or date logic. The test was added in commit `16ed449`
  dated 2026-12-20. `ReportFilter.initial()` sets `dateTo` to `DateTime.now()`,
  and the test calls only `setDateFrom(2026-12-01)`, so the end date resolves
  to the current day (`2026-12-28`). Running the single test alone reproduces
  the same failure at line 722. It is pre-existing and date-dependent, and
  was left unchanged.
- Backend tests were not run: no backend file or behavior was touched
  (pre-existing unrelated backend working-tree changes were preserved).

## Remaining limitations

- Forms marked ◐ keep their existing equivalent validation; they do not
  emit the shared summary toast. They were not weakened or changed.
- `purchase_line_dialog` has no text field for the product selector, so its
  product-required error appears in the bottom error line + toast rather
  than as a field border.
- `invoice_form_dialog` reports client/lines problems as section errors
  (message under the section + toast) rather than a text-field border.
- `product_transfer_dialog` is a selection/export workflow with existing
  localized inline + toast error feedback; it has no required text field
  that warrants a red-border form treatment.
- Debt/supplier payment and manual-debt/loyalty dialogs keep Submit disabled
  while invalid (existing behavior); their feedback is live on the field, so
  no invalid submission toast exists for those fields.
