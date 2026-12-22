import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nutriwise/main.dart';

void main() {
  testWidgets('shows failure, then success after retry', (tester) async {
    var calls = 0;
    final client = MockClient((_) async {
      return ++calls == 1
          ? http.Response('{"status":"error"}', 503)
          : http.Response('{"status":"ok"}', 200);
    });

    await tester.pumpWidget(NutriwiseApp(client: client));
    await tester.pumpAndSettle();
    expect(find.text('Cannot reach server'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Server connected'), findsOneWidget);
  });
}
