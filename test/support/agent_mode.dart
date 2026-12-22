import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:night_reader/core/reader_agent/agent_mode.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';

/// 只讓量測工具能從 AI 分頁進入書源清單，不連線到模型。
Future<void> enableTestAgentMode() async {
  FlutterSecureStorage.setMockInitialValues({});
  await const AgentConfig(
    baseUrl: 'https://api.example/v1',
    model: 'demo',
  ).save();
  await AgentMode.setEnabled(true);
}
