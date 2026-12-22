import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_mode.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const api = AgentConfig(baseUrl: 'https://api.example/v1', model: 'reader');
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    await AgentMode.load();
  });

  test('啟用需要可用 API，重開保留選擇，移除最後一個 API 連同偏好一起關閉', () async {
    expect(await AgentMode.setEnabled(true), isFalse);
    final a = await api.save();
    final b = await api.save(add: true);
    expect(AgentMode.enabled.value, isFalse);
    expect(await AgentMode.setEnabled(true), isTrue);
    await AgentProfiles.remove(a.serviceId);
    await AgentMode.load();
    expect(AgentMode.enabled.value, isTrue);
    await AgentMode.setEnabled(false);
    await Future.wait([
      AgentMode.setEnabled(true),
      AgentProfiles.remove(b.serviceId),
    ]);
    expect(AgentMode.enabled.value, isFalse);
    expect(AgentMode.available.value, isFalse);
    expect(
      (await SharedPreferences.getInstance()).getBool(AgentMode.preferenceKey),
      isFalse,
    );
    await api.save();
    await AgentMode.load();
    expect(AgentMode.enabled.value, isFalse);
  });

  test('無效舊設定不啟用 AI', () async {
    FlutterSecureStorage.setMockInitialValues({
      AgentConfig.preference:
          '{"baseUrl":"http://invalid.example","model":"reader"}',
    });
    SharedPreferences.setMockInitialValues({AgentMode.preferenceKey: true});
    await AgentMode.load();
    expect(AgentMode.available.value, isFalse);
    expect(await AgentMode.setEnabled(true), isFalse);
    expect(
      (await SharedPreferences.getInstance()).getBool(AgentMode.preferenceKey),
      isFalse,
    );
  });
}
