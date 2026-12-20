import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/services/update_service.dart';

void main() {
  group('UpdateService repository configuration', () {
    test('uses default repository when no override is passed', () {
      final service = UpdateService();
      expect(service.targetRepository, UpdateService.defaultRepository);
    });

    test('uses custom repository when explicitly provided', () {
      final service = UpdateService(repository: '  Mokidor/fluxdo  ');
      expect(service.targetRepository, 'Mokidor/fluxdo');
    });

    test('falls back to default repository when override is blank', () {
      final service = UpdateService(repository: '   ');
      expect(service.targetRepository, UpdateService.defaultRepository);
    });
  });
}
