/// Nutrient amounts keyed like `protein_g` (the suffix is the unit).
/// A missing key means "unknown", never zero.
typedef Nutrients = Map<String, double>;

/// Every nutrient the app accepts: the keys of the backend's USDA importer.
const nutrientKeys = <String>{
  'energy_kcal', 'protein_g', 'fat_g', 'carbohydrate_g', 'fiber_g', //
  'sugars_g', 'saturated_fat_g', 'vitamin_a_ug', 'vitamin_c_mg',
  'vitamin_d_ug', 'vitamin_e_mg', 'vitamin_k_ug', 'thiamin_mg',
  'riboflavin_mg', 'niacin_mg', 'vitamin_b6_mg', 'folate_ug',
  'vitamin_b12_ug', 'calcium_mg', 'iron_mg', 'magnesium_mg',
  'phosphorus_mg', 'potassium_mg', 'sodium_mg', 'zinc_mg', 'copper_mg',
  'manganese_mg', 'selenium_ug',
};

/// A portion for display: whole grams from 10, one decimal below that, and
/// never "0 g" for a portion above zero. Not through `round()`, whose integer
/// result stops at 9223372036854775807; huge values show as they are.
String portion(double grams) {
  if (grams >= 10) return '${grams.toStringAsFixed(0)} g';
  if (grams > 0 && grams < 0.1) return '<0.1 g';
  // Adding zero turns -0.0 into 0.0.
  return '${(grams + 0.0).toStringAsFixed(1).replaceFirst('.0', '')} g';
}

Nutrients scale(Nutrients per100g, double grams) => {
  for (final e in per100g.entries) e.key: e.value * grams / 100,
};

/// Sum per nutrient, with how many of the entries had a value for it.
Map<String, ({double sum, int known})> totals(Iterable<Nutrients> entries) {
  final result = <String, ({double sum, int known})>{};
  for (final nutrients in entries) {
    for (final e in nutrients.entries) {
      final old = result[e.key] ?? (sum: 0.0, known: 0);
      result[e.key] = (sum: old.sum + e.value, known: old.known + 1);
    }
  }
  return result;
}

String label(String key) {
  if (key == 'energy_kcal') return 'Calories';
  final name = key.substring(0, key.lastIndexOf('_')).replaceAll('_', ' ');
  return name[0].toUpperCase() + name.substring(1);
}

String amount(String key, double value) {
  final unit = key.substring(key.lastIndexOf('_') + 1);
  final digits = value >= 100 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${unit == 'ug' ? 'µg' : unit}';
}

// A comma is a decimal mark only before one or two digits: "1,500" may well
// mean fifteen hundred, so it is refused rather than guessed.
final _commaDecimal = RegExp(r'^[+-]?\d*,\d{1,2}$');

/// Parses user input; null unless it is a number within [min, max].
double? parseAmount(String text, {double min = 0, required double max}) {
  var input = text.trim();
  if (input.contains(',')) {
    if (!_commaDecimal.hasMatch(input)) return null;
    input = input.replaceFirst(',', '.');
  }
  final value = double.tryParse(input);
  if (value == null || !(value >= min && value <= max)) return null;
  return value == 0 ? 0.0 : value; // Never -0.0.
}

/// Why [text] was refused: its comma, or else [otherwise].
String amountError(String text, String otherwise) =>
    text.contains(',') && !_commaDecimal.hasMatch(text.trim())
    ? 'Use a comma only before 1 or 2 decimals, like 1,5. '
          'No thousands separators.'
    : otherwise;
