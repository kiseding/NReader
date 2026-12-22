import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:langchain/langchain.dart' as lc;
import 'package:langchain_openai/langchain_openai.dart';
import 'package:mcp_dart/mcp_dart.dart' as mcp;

import 'agent_services.dart';

typedef AgentRetry = Future<Map> Function(Future<Map> Function());
typedef AgentToolHandler = Future<Object> Function(
  String,
  Map<String, dynamic>,
);

/// Only a local callback may finish a run with a verified result. In particular,
/// a catalogue (including its URLs) never goes into the model's transcript.
class AgentDone<T extends Object> {
  const AgentDone(this.value);
  final T value;
}

/// LangChain adapter for the configured gateway, reasoning fallback, timeouts and Dio cancellation
/// in AgentServices.complete, including for services supplied by tests.
class NightReaderChatModel extends ChatOpenAI {
  NightReaderChatModel(this.services, this.token, {this.retry, this.available})
    : super(
        defaultOptions: ChatOpenAIOptions(model: services.config.model),
        encoding: 'cl100k_base',
      );

  final AgentServices services;
  final CancelToken token;
  final AgentRetry? retry;
  final bool Function(String)? available;

  @override
  Future<lc.ChatResult> invoke(
    lc.PromptValue input, {
    ChatOpenAIOptions? options,
  }) async {
    if (token.isCancelled) throw token.cancelError!;
    final messages = input.toChatMessages().map(_message).toList();
    final tools = <Map<String, dynamic>>[
      for (final tool
          in options?.tools ?? defaultOptions.tools ?? const <lc.ToolSpec>[])
        if (available?.call(tool.name) ?? true)
          {
            'type': 'function',
            'function': {
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.inputJsonSchema,
            },
          },
    ];
    Future<Map> send() => services.complete(messages, tools, token);
    final result = await (retry?.call(send) ?? send());
    if (token.isCancelled) throw token.cancelError!;
    final raw = result['tool_calls'];
    if (raw != null && raw is! List) throw const FormatException();
    final ids = <String>{};
    final calls = <lc.AIChatMessageToolCall>[];
    if (raw is List) {
      for (final call in raw) {
        if (call case {
          'function': {
            'name': final String name,
            'arguments': final String arguments,
          },
        }) {
          // A single terminal rule selection needs no follow-up tool message.
          final id =
              call['id'] ?? (name == 'select_rules' ? 'select_rules' : null);
          final args = jsonDecode(arguments);
          if (id is! String ||
              id.trim().isEmpty ||
              !ids.add(id) ||
              args is! Map<String, dynamic>) {
            throw const FormatException('工具呼叫格式無效');
          }
          if (!tools.any((t) => t['function']['name'] == name)) {
            throw const AgentFailure('模型要求了不支援的工具。');
          }
          calls.add(
            lc.AIChatMessageToolCall(
              id: id,
              name: name,
              argumentsRaw: arguments,
              arguments: args,
            ),
          );
        } else {
          throw const FormatException('工具呼叫格式無效');
        }
      }
    }
    final content = result['content'];
    return lc.ChatResult(
      id: result['id']?.toString() ?? '',
      output: lc.AIChatMessage(
        content: [
          if (result['reasoning_content'] case final String reasoning
              when calls.isNotEmpty)
            lc.AIChatMessageReasoningBlock(reasoning: reasoning),
          if (content is String && content.isNotEmpty)
            lc.AIChatMessageTextBlock(text: content),
          ...calls,
        ],
      ),
      finishReason: calls.isEmpty
          ? lc.FinishReason.stop
          : lc.FinishReason.toolCalls,
      metadata: const {},
      usage: const lc.LanguageModelUsage(),
    );
  }

  @override
  Stream<lc.ChatResult> stream(
    lc.PromptValue input, {
    ChatOpenAIOptions? options,
  }) async* {
    yield await invoke(input, options: options);
  }

  static Map<String, dynamic> _message(lc.ChatMessage message) => {
    'role': switch (message) {
      lc.SystemChatMessage() => 'system',
      lc.AIChatMessage() => 'assistant',
      lc.ToolChatMessage() => 'tool',
      _ => 'user',
    },
    'content': message.contentAsString,
    if (message is lc.AIChatMessage && message.toolCalls.isNotEmpty) ...{
      'content': null,
      for (final block
          in message.content.whereType<lc.AIChatMessageReasoningBlock>())
        'reasoning_content': block.reasoning,
      'tool_calls': [
        for (final call in message.toolCalls)
          {
            'id': call.id,
            'type': 'function',
            'function': {'name': call.name, 'arguments': call.argumentsRaw},
          },
      ],
    },
    if (message is lc.ToolChatMessage) 'tool_call_id': message.toolCallId,
  };
}

Future<String> summarizeConversation(
  AgentServices services,
  CancelToken token,
  String instruction,
  String transcript,
) async {
  final model = NightReaderChatModel(services, token);
  try {
    final result = await model.invoke(
      lc.PromptValue.chat([
        lc.ChatMessage.system(instruction),
        lc.ChatMessage.humanText(transcript),
      ]),
    );
    return result.outputAsString.trim();
  } finally {
    model.close();
  }
}

/// A private MCP session per run. The executor invokes tools sequentially;
/// domain exceptions and terminal values stay local to this session.
class LocalMcpToolBridge {
  LocalMcpToolBridge(
    List<Map<String, dynamic>> definitions,
    AgentToolHandler invoke,
    this.token,
  ) {
    // The SDK's default diagnostics go to stderr, including validation errors
    // which may contain reader queries or model-supplied arguments.
    mcp.silenceMcpLogs();
    for (final definition in definitions) {
      final function = definition['function'] as Map;
      final name = function['name'] as String;
      final description = function['description'] as String;
      final schema = Map<String, dynamic>.from(function['parameters'] as Map);
      _server.registerTool(
        name,
        description: description,
        inputSchema: mcp.JsonObject.fromJson(
          definition['mcpParameters'] ?? schema,
        ),
        callback: (args, _) async {
          try {
            if (token.isCancelled) throw token.cancelError!;
            final value = await invoke(name, args);
            if (token.isCancelled) throw token.cancelError!;
            if (value is AgentDone) _done = value;
            return mcp.CallToolResult(
              content: [
                mcp.TextContent(
                  text: value is AgentDone
                      ? '{"done":true}'
                      : jsonEncode(value),
                ),
              ],
            );
          } catch (error, stack) {
            _failure = (error, stack);
            return mcp.CallToolResult(
              isError: true,
              content: [mcp.TextContent(text: '工具執行失敗。')],
            );
          }
        },
      );
      tools.add(
        lc.Tool.fromFunction<Map<String, dynamic>, String>(
          name: name,
          description: description,
          inputJsonSchema: schema,
          getInputFromJson: (json) => json,
          func: (args) => _call(name, args),
        ),
      );
    }
  }

  final CancelToken token;
  final tools = <lc.Tool>[];
  final _server = mcp.McpServer(
    const mcp.Implementation(name: 'night-reader', version: '1'),
  );
  final _client = mcp.McpClient(
    const mcp.Implementation(name: 'night-reader-agent', version: '1'),
  );
  final _requests = StreamController<List<int>>.broadcast();
  final _responses = StreamController<List<int>>.broadcast();
  Future<void>? _connection;
  AgentDone? _done;
  (Object, StackTrace)? _failure;

  Future<void> _connect() async {
    await _server.connect(
      mcp.IOStreamTransport(stream: _requests.stream, sink: _responses.sink),
    );
    await _client.connect(
      mcp.IOStreamTransport(stream: _responses.stream, sink: _requests.sink),
    );
  }

  Future<String> _call(String name, Map<String, dynamic> args) async {
    if (token.isCancelled) throw token.cancelError!;
    await (_connection ??= _connect());
    if (token.isCancelled) throw token.cancelError!;
    final result = await _client.callTool(
      mcp.CallToolRequest(name: name, arguments: args),
      // A parent may wait for several site agents. Their own requests are bounded.
      options: const mcp.RequestOptions(timeoutEnabled: false),
    );
    if (token.isCancelled) throw token.cancelError!;
    if (_failure case (final error, final stack)) {
      Error.throwWithStackTrace(error, stack);
    }
    if (result.isError) throw const FormatException('工具參數無效');
    return result.content.whereType<mcp.TextContent>().single.text;
  }

  Future<void> close() async {
    try {
      await _client.close();
    } finally {
      try {
        await _server.close();
      } finally {
        await Future.wait([_requests.close(), _responses.close()]);
      }
    }
  }
}

class _NightReaderAgent extends lc.ToolsAgent {
  _NightReaderAgent({
    required super.llmChain,
    required super.tools,
    required this.limit,
    required this.priority,
    required this.beforePlan,
  });
  final int limit;
  final Set<String> priority;
  final void Function(int)? beforePlan;
  int _round = 0;

  @override
  Future<List<lc.BaseAgentAction>> plan(lc.AgentPlanInput input) async {
    beforePlan?.call(_round++);
    final actions = await super.plan(input);
    // Check the entire batch before dropping redundant searches or doing I/O.
    final calls = actions.whereType<lc.AgentAction>();
    if (calls.length > limit) throw const AgentFailure('工具呼叫過多，請縮小查詢範圍。');
    final terminal = calls.where((a) => priority.contains(a.tool));
    if (terminal.length > 1) throw const AgentFailure('請一次查詢一部作品。');
    return terminal.isEmpty ? actions : [terminal.single];
  }

  @override
  lc.AgentFinish returnStoppedResponse(
    lc.AgentEarlyStoppingMethod method,
    List<lc.AgentStep> steps,
  ) => const lc.AgentFinish(returnValues: {'output': ''});
}

class _NightReaderExecutor extends lc.AgentExecutor {
  _NightReaderExecutor({
    required super.agent,
    required super.maxIterations,
    required this.bridge,
  });
  final LocalMcpToolBridge bridge;

  @override
  Future<(lc.AgentFinish?, List<lc.AgentStep>?)> takeNextStep(
    Map<String, lc.Tool> tools,
    lc.ChainValues inputs,
    List<lc.AgentStep> steps,
  ) async {
    final actions = await agent.plan(lc.AgentPlanInput(inputs, steps));
    final next = <lc.AgentStep>[];
    for (final action in actions) {
      if (action is lc.AgentFinish) return (action, null);
      final call = action as lc.AgentAction;
      final tool = tools[call.tool]!;
      final observation = await tool.invoke(
        tool.getInputFromJson(call.toolInput),
      );
      if (bridge._done case final done?) {
        return (lc.AgentFinish(returnValues: {'output': done}), null);
      }
      next.add(lc.AgentStep(action: call, observation: observation as String));
    }
    return (null, next);
  }
}

Future<Object> runNightReaderAgent({
  required AgentServices services,
  required CancelToken token,
  required List<Map<String, dynamic>> history,
  required List<Map<String, dynamic>> tools,
  required AgentToolHandler invoke,
  required int maxIterations,
  int maxToolCalls = 4,
  Set<String> priority = const {},
  AgentRetry? retry,
  void Function(int)? beforePlan,
  bool Function(String)? available,
}) async {
  if (token.isCancelled) throw token.cancelError!;
  final bridge = LocalMcpToolBridge(tools, invoke, token);
  final model = NightReaderChatModel(
    services,
    token,
    retry: retry,
    available: available,
  );
  try {
    // Pass the full, literal conversation as messages. This also keeps braces in
    // user text and summaries out of the template language.
    final messages = <lc.ChatMessage>[
      for (final m in history)
        switch (m['role']) {
          'system' => lc.ChatMessage.system(m['content'] as String),
          'assistant' => lc.ChatMessage.aiText(m['content'] as String),
          _ => lc.ChatMessage.humanText(m['content'] as String),
        },
    ];
    final agent = _NightReaderAgent(
      llmChain: lc.LLMChain(
        llm: model,
        llmOptions: model.defaultOptions.copyWith(tools: bridge.tools),
        prompt: lc.ChatPromptTemplate.fromPromptMessages([
          lc.ChatMessagePromptTemplate.messagePlaceholder(
            lc.ToolsAgent.agentInputKey,
          ),
          lc.ChatMessagePromptTemplate.messagesPlaceholder(
            lc.BaseActionAgent.agentScratchpadInputKey,
          ),
        ]),
      ),
      tools: bridge.tools,
      limit: maxToolCalls,
      priority: priority,
      beforePlan: beforePlan,
    );
    final executor = _NightReaderExecutor(
      agent: agent,
      maxIterations: maxIterations,
      bridge: bridge,
    );
    final output = await Future.any<lc.ChainValues>([
      executor.call({
        lc.ToolsAgent.agentInputKey: messages,
      }, returnOnlyOutputs: true),
      token.whenCancel.then<lc.ChainValues>((error) => throw error),
    ]);
    if (token.isCancelled) throw token.cancelError!;
    return output[lc.BaseActionAgent.agentReturnKey] as Object;
  } finally {
    model.close();
    await bridge.close();
  }
}
