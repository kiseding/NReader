import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/night_reader_chat_model.dart';
import 'package:night_reader/features/explore/reader_agent.dart';

class _Model extends AgentServices {
  _Model(this.replies) : super(const AgentConfig(model: 'custom'));
  final List<Map> replies;
  final requests = <List<Map<String, dynamic>>>[];

  @override
  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    requests.add(messages);
    return replies.removeAt(0);
  }
}

void main() {
  const history = [
    {'role': 'system', 'content': 'S'},
    {'role': 'assistant', 'content': 'A'},
    {'role': 'user', 'content': '{name} {agent_scratchpad}'},
  ];
  Map batch(int n) => {
    'reasoning_content': 'R',
    'tool_calls': [
      for (var i = 0; i < n; i++)
        {
          'id': 'c$i',
          'type': 'function',
          'function': {
            'name': 'inspect',
            'arguments': jsonEncode({'id': i}),
          },
        },
    ],
  };
  Future<Object> run(_Model model, CancelToken token, AgentToolHandler invoke) {
    addTearDown(model.close);
    return runNightReaderAgent(
      services: model,
      token: token,
      history: history,
      tools: [
        ReaderAgent.tool(
          'inspect',
          'inspect',
          {
            'id': {'type': 'integer'},
          },
          ['id'],
        ),
      ],
      maxIterations: 3,
      invoke: invoke,
    );
  }

  test('多輪工具保留原文、推理、成批呼叫和依序對應的結果', () async {
    final model = _Model([
      batch(2),
      {'content': 'final'},
    ]);
    final output = await run(model, CancelToken(), (_, args) async => args);
    expect(output, 'final');
    expect(model.requests.first, history);
    final next = model.requests.last;
    expect(next.take(3), history);
    expect(next, hasLength(6));
    expect(next[3]['reasoning_content'], 'R');
    expect(next[3]['tool_calls'], batch(2)['tool_calls']);
    for (var i = 0; i < 2; i++) {
      expect(next[4 + i], {
        'role': 'tool',
        'tool_call_id': 'c$i',
        'content': '{"id":$i}',
      });
    }
  });

  test('超量的一批不執行任何工具', () async {
    var calls = 0;
    await expectLater(
      run(_Model([batch(5)]), CancelToken(), (_, _) async => ++calls),
      throwsA(isA<AgentFailure>()),
    );
    expect(calls, 0);
  });

  test('MCP 呼叫中取消，無需等待工具、也不執行後續步驟', () async {
    final started = Completer<void>();
    final result = Completer<Object>();
    final token = CancelToken();
    var calls = 0;
    final future = run(_Model([batch(2)]), token, (_, _) async {
      calls++;
      started.complete();
      return result.future;
    });
    await started.future;
    token.cancel();
    await expectLater(
      future.timeout(const Duration(seconds: 3)),
      throwsA(isA<DioException>()),
    );
    result.complete('late');
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);
  });

  test('模型的 JSON 文字只能顯示，不能當成查章指令', () async {
    const text = '{"action":"catalog","chapter":3}';
    final model = _Model([
      {'content': text},
    ]);
    addTearDown(model.close);
    final reply = await ReaderAgent(model)
        .ask([(role: 'user', content: 'hi')], CancelToken());
    expect(jsonDecode(reply), {'action': 'chat', 'text': text, 'books': []});
  });
}
