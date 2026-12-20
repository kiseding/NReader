import 'dart:async';

import 'package:flutter/material.dart';
import 'package:night_reader/core/network/local_network.dart';
import 'package:night_reader/core/network/source_webview_guard.dart';
import 'package:night_reader/core/source/public_pages.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// The only result is explicit consent to retry a public request. This browser
/// never reads page content, exports cookies or exposes a script bridge.
class PublicVerificationPage extends StatefulWidget {
  const PublicVerificationPage({super.key, required this.uri});
  final Uri uri;

  @override
  State<PublicVerificationPage> createState() => _PublicVerificationPageState();
}

class _PublicVerificationPageState extends State<PublicVerificationPage> {
  WebViewController? _controller;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<bool> _allowed(String url, {bool main = true}) async {
    final uri = Uri.tryParse(url)?.removeFragment();
    if (uri == null ||
        !PublicPages.valid(uri) ||
        (main && uri.origin != widget.uri.origin)) {
      return false;
    }
    return await backgroundPageBlocked(
          url,
          policy: SourceNetPolicy.publicOnlyPinned,
          isMainFrame: main,
        ) ==
        null;
  }

  Future<void> _open() async {
    try {
      if (WebViewPlatform.instance == null ||
          !await _allowed('${widget.uri}')) {
        throw const FormatException();
      }
      if (!mounted) return;
      final controller = WebViewController();
      await blockLocalFiles(controller);
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) async =>
              await _allowed(request.url, main: request.isMainFrame)
              ? NavigationDecision.navigate
              : NavigationDecision.prevent,
          onSslAuthError: (error) => error.cancel(),
          onWebResourceError: (error) {
            if (mounted && error.isForMainFrame == true) {
              setState(() => _failed = true);
            }
          },
        ),
      );
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      if (!mounted) return;
      setState(() => _controller = controller);
      await controller.loadRequest(widget.uri);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppChrome.of(context).groupedBackground,
    appBar: GlassNavHeader(
      readable: false,
      title: widget.uri.host,
      translateTitle: false,
      leading: GlassIconButton(
        icon: Icons.arrow_back_ios_new_rounded,
        tooltip: '返回',
        onPressed: () => Navigator.pop(context, false),
      ),
      actions: [
        if (_controller != null && !_failed)
          GlassIconButton(
            icon: Icons.check_rounded,
            tooltip: '已验证，重试',
            onPressed: () => Navigator.pop(context, true),
          ),
      ],
    ),
    body: _failed
        ? const Center(child: Text('无法打开验证页面，请返回后稍后再试。'))
        : _controller == null
        ? const LinearProgressIndicator()
        : WebViewWidget(controller: _controller!),
  );
}
