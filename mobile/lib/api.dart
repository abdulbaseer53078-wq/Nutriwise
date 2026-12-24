import 'dart:convert';

import 'package:http/http.dart' as http;

import 'diary.dart';
import 'nutrition.dart';

// 10.0.2.2 is the host machine as seen from the Android emulator. Override with
// --dart-define=API_URL=http://... for the iOS simulator or a physical device.
const apiUrl = String.fromEnvironment(
  'API_URL',
  defaultValue: 'http://10.0.2.2:8000',
);

typedef Food = ({String name, Nutrients per100g});

Future<List<Food>> searchFoods(http.Client client, String query) async {
  final uri = Uri.parse(
    '$apiUrl/api/v1/foods',
  ).replace(queryParameters: {'q': query});
  final response = await client.get(uri).timeout(const Duration(seconds: 10));
  if (response.statusCode != 200) {
    throw http.ClientException('HTTP ${response.statusCode}', uri);
  }
  final body = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
  return [
    for (final item in body['items'] as List)
      (
        name: item['name'] as String,
        per100g: toNutrients(item['per_100g'])
          ..removeWhere((key, _) => !nutrientKeys.contains(key)),
      ),
  ];
}
