import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:night_reader/core/utils/illustration_markers.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 内置图片加速模式：免费公共 CDN 优先，遇防盗链或失败时自动回退源站直连。
enum ImageProxyMode {
  wsrv('wsrv', 'wsrv.nl（默认加速）'),
  photon('photon', 'WordPress Photon'),
  custom('custom', '自定义代理'),
  off('off', '关闭（直连）');

  const ImageProxyMode(this.id, this.label);

  final String id;
  final String label;

  static ImageProxyMode fromId(String? raw) {
    for (final mode in values) {
      if (mode.id == raw) return mode;
    }
    return ImageProxyMode.wsrv;
  }
}

/// 图片加速服务：支持内置免费 CDN（`wsrv.nl` / `i0.wp.com`）与自定义代理，
/// 自动跳过局域网/本地地址，并在目标站点校验防盗链（403/404/非图片）时
/// 记住该域名并无感回退源站直连。
abstract final class ImageProxyService {
  static const _modeKey = 'image_proxy.mode';
  static const _customUrlKey = 'image_proxy.custom_url';

  static final ValueNotifier<ImageProxyMode> modeListenable =
      ValueNotifier<ImageProxyMode>(ImageProxyMode.wsrv);

  static ImageProxyMode _mode = ImageProxyMode.wsrv;
  static String _customUrl = '';
  static bool _initialized = false;

  /// 本次运行中经代理失败（如防盗链拦截）的源图域名，自动直连避免重复耗时。
  static final Set<String> _bypassedHosts = <String>{};

  static ImageProxyMode get mode => _mode;
  static String get customUrl => _customUrl;

  static String get displaySummary => switch (_mode) {
    ImageProxyMode.custom =>
      _customUrl.trim().isEmpty ? '自定义（未填写）' : '自定义代理',
    _ => _mode.label,
  };

  /// 从本地偏好读取图片加速设置。
  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _mode = ImageProxyMode.fromId(prefs.getString(_modeKey));
      _customUrl = prefs.getString(_customUrlKey)?.trim() ?? '';
      modeListenable.value = _mode;
    } catch (_) {
      // 测试环境或初始化前允许回退默认值。
    }
  }

  static Future<void> setMode(ImageProxyMode next) async {
    _mode = next;
    _bypassedHosts.clear();
    modeListenable.value = next;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_modeKey, next.id);
    } catch (_) {}
  }

  static Future<void> setCustomUrl(String url) async {
    _customUrl = url.trim();
    _bypassedHosts.clear();
    modeListenable.value = _mode;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_customUrlKey, _customUrl);
    } catch (_) {}
  }

  /// 记录代理失败的源图域名，后续同域名直接走源站直连。
  static void markBypassed(String host) {
    final normalized = host.trim().toLowerCase();
    if (normalized.isNotEmpty) _bypassedHosts.add(normalized);
  }

  @visibleForTesting
  static void resetForTest({
    ImageProxyMode mode = ImageProxyMode.off,
    String customUrl = '',
  }) {
    _mode = mode;
    _customUrl = customUrl;
    _initialized = true;
    _bypassedHosts.clear();
    modeListenable.value = mode;
  }

  static bool _shouldSkipHost(String host) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return true;
    if (_bypassedHosts.contains(h)) return true;
    if (h == 'localhost' ||
        h.endsWith('.local') ||
        h == 'wsrv.nl' ||
        h == 'images.weserv.nl' ||
        h.endsWith('.wp.com')) {
      return true;
    }
    final ip = InternetAddress.tryParse(h);
    if (ip != null) {
      if (ip.isLoopback || ip.isLinkLocal) return true;
      if (ip.type == InternetAddressType.IPv4) {
        final b = ip.rawAddress;
        if (b[0] == 10 ||
            (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
            (b[0] == 192 && b[1] == 168)) {
          return true;
        }
      }
    }
    return false;
  }

  /// 生成加速后的图片地址；若未启用、属于本地/已绕过域名或自定义地址无效，返回 null。
  static Uri? proxiedUri(Uri original, {Uri? referer}) {
    if (_mode == ImageProxyMode.off) return null;
    if (original.scheme != 'http' && original.scheme != 'https') return null;
    if (_shouldSkipHost(original.host)) return null;

    switch (_mode) {
      case ImageProxyMode.off:
        return null;
      case ImageProxyMode.wsrv:
        return Uri.https('wsrv.nl', '/', {
          'url': original.toString(),
          'output': 'webp',
          'q': '85',
        });
      case ImageProxyMode.photon:
        final stripped = original.toString().replaceFirst(
          RegExp(r'^https?://'),
          '',
        );
        return Uri.tryParse('https://i0.wp.com/$stripped');
      case ImageProxyMode.custom:
        final template = _customUrl.trim();
        if (template.isEmpty) return null;
        final encodedUrl = Uri.encodeComponent(original.toString());
        final encodedRef = Uri.encodeComponent(referer?.toString() ?? '');
        if (template.contains('{url}')) {
          final filled = template
              .replaceAll('{url}', encodedUrl)
              .replaceAll('{ref}', encodedRef);
          return Uri.tryParse(filled);
        }
        final sep = template.contains('?')
            ? (template.endsWith('?') || template.endsWith('&') ? '' : '&')
            : '?url=';
        final target = template.endsWith('=')
            ? '$template$encodedUrl'
            : '$template$sep$encodedUrl';
        return Uri.tryParse(target);
    }
  }

  /// 通过当前加速节点拉取图片字节并校验图片头；失败时返回 null（调用方自动回退直连）。
  static Future<Uint8List?> tryFetchBytes(
    Uri original, {
    Uri? referer,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final target = proxiedUri(original, referer: referer);
    if (target == null) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(target).timeout(timeout);
      req.headers.set(
        HttpHeaders.acceptHeader,
        'image/webp,image/avif,image/*,*/*;q=0.8',
      );
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/126.0 Mobile Safari/537.36',
      );
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        if (resp.statusCode == 403 ||
            resp.statusCode == 404 ||
            resp.statusCode == 422 ||
            resp.statusCode == 451) {
          markBypassed(original.host);
        }
        return null;
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(timeout)) {
        builder.add(chunk);
        if (builder.length > 20 * 1024 * 1024) {
          return null;
        }
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty || ImageSize.ofBytes(bytes) == null) {
        markBypassed(original.host);
        return null;
      }
      return bytes;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
