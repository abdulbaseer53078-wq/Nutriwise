/// Nutrient amounts keyed like `protein_g` (the suffix is the unit).
/// A missing key means "unknown", never zero.
typedef Nutrients = Map<String, double>;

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

/// Parses user input; null unless it is a number within [min, max].
double? parseAmount(String text, {double min = 0, required double max}) {
  final value = double.tryParse(text.trim().replaceAll(',', '.'));
  return value != null && value >= min && value <= max ? value : null;
}
