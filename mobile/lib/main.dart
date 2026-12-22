import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

// 10.0.2.2 is the host machine as seen from the Android emulator. Override with
// --dart-define=API_URL=http://... for the iOS simulator or a physical device.
const apiUrl = String.fromEnvironment(
  'API_URL',
  defaultValue: 'http://10.0.2.2:8000',
);

void main() => runApp(NutriwiseApp(client: http.Client()));

class NutriwiseApp extends StatelessWidget {
  const NutriwiseApp({super.key, required this.client});

  final http.Client client;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Nutriwise',
    home: HealthScreen(client: client),
  );
}

class HealthScreen extends StatefulWidget {
  const HealthScreen({super.key, required this.client});

  final http.Client client;

  @override
  State<HealthScreen> createState() => _HealthScreenState();
}

class _HealthScreenState extends State<HealthScreen> {
  late Future<bool> _healthy = _check();

  Future<bool> _check() async {
    try {
      final response = await widget.client
          .get(Uri.parse('$apiUrl/api/v1/health'))
          .timeout(const Duration(seconds: 5));
      return response.statusCode == 200 &&
          (jsonDecode(response.body) as Map)['status'] == 'ok';
    } catch (_) {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Nutriwise')),
    body: Center(
      child: FutureBuilder<bool>(
        future: _healthy,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const CircularProgressIndicator(
              semanticsLabel: 'Checking server',
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                snapshot.data == true
                    ? 'Server connected'
                    : 'Cannot reach server',
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => setState(() {
                  _healthy = _check();
                }),
                child: const Text('Retry'),
              ),
            ],
          );
        },
      ),
    ),
  );
}
