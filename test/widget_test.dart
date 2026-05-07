// Phase 1 ships UI scaffolding only — meaningful widget tests come
// after offline ops land in Phase 3 (then we can mock the API client
// and cover the full create-invoice/save-locally flow).
//
// Stub kept so `flutter test` doesn't fail with the default template.
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('placeholder', () {
    expect(1 + 1, 2);
  });
}
