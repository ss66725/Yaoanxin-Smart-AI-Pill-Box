import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../widgets/state_views.dart';

/// 按需打开的 ESP32 摄像头预览。
///
/// 默认没有任何轮询。只有用户从首页进入本页面后才请求网关的 PNG 快照；
/// 每张完成后等待 [refreshInterval] 再取下一张；离开页面或 App 切到后台会立即停止。
/// 不调用识药/视觉模型，也不会改变板子的人脸识别。
class CameraPreviewPage extends StatefulWidget {
  const CameraPreviewPage({super.key, required this.appState});

  final AppState appState;

  /// 两次成功/失败请求之间的等待时间（请求本身最多 12 秒）。
  static const Duration refreshInterval = Duration(seconds: 3);

  @override
  State<CameraPreviewPage> createState() => _CameraPreviewPageState();
}

class _CameraPreviewPageState extends State<CameraPreviewPage>
    with WidgetsBindingObserver {
  Uint8List? _imageBytes;
  String? _error;
  DateTime? _updatedAt;
  bool _loading = false;
  bool _paused = false;
  bool _lifecyclePaused = false;
  bool _disposed = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_fetchFrame());
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    if (state != AppLifecycleState.resumed) {
      _lifecyclePaused = true;
      _timer?.cancel();
      _timer = null;
      if (mounted) setState(() {});
      return;
    }
    if (!_lifecyclePaused) return;
    _lifecyclePaused = false;
    if (mounted) setState(() {});
    if (!_paused) unawaited(_fetchFrame());
  }

  void _scheduleNext() {
    if (_disposed || _paused || _lifecyclePaused || _loading) return;
    _timer?.cancel();
    _timer = Timer(CameraPreviewPage.refreshInterval, () {
      _timer = null;
      unawaited(_fetchFrame());
    });
  }

  /// 手动刷新可以暂停状态下只取一张；自动轮询只在未暂停、App 前台时调度。
  Future<void> _fetchFrame({bool manual = false}) async {
    if (_disposed || _loading) return;
    if (!manual && (_paused || _lifecyclePaused)) return;
    _timer?.cancel();
    _timer = null;
    setState(() {
      _loading = true;
    });
    try {
      final bytes = await widget.appState.api.fetchCameraSnapshot();
      if (!mounted) return;
      setState(() {
        _imageBytes = bytes;
        _updatedAt = DateTime.now();
        _error = null;
        _loading = false;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取摄像头画面失败：$e';
        _loading = false;
      });
    }
    _scheduleNext();
  }

  void _togglePaused() {
    if (_paused) {
      setState(() {
        _paused = false;
      });
      if (!_lifecyclePaused) unawaited(_fetchFrame());
    } else {
      _timer?.cancel();
      _timer = null;
      setState(() {
        _paused = true;
      });
    }
  }

  String _clock(DateTime time) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }

  Widget _buildStatus(ThemeData theme) {
    final cs = theme.colorScheme;
    if (_error != null && _imageBytes == null) {
      return StatusBadge(
        label: '暂时看不到画面',
        icon: Icons.videocam_off_outlined,
        background: cs.errorContainer,
        foreground: cs.onErrorContainer,
      );
    }
    if (_paused || _lifecyclePaused) {
      return StatusBadge(
        label: _lifecyclePaused ? '已切到后台，暂停' : '已暂停',
        icon: Icons.pause_circle_outline,
        background: cs.surfaceContainerHighest,
        foreground: cs.onSurfaceVariant,
      );
    }
    if (_loading && _imageBytes == null) {
      return StatusBadge(
        label: '正在读取画面…',
        icon: Icons.hourglass_bottom,
        background: cs.secondaryContainer,
        foreground: cs.onSecondaryContainer,
      );
    }
    return StatusBadge(
      label: '实时预览中',
      icon: Icons.videocam_outlined,
      background: cs.primaryContainer,
      foreground: cs.onPrimaryContainer,
    );
  }

  Widget _buildImage(ThemeData theme) {
    final cs = theme.colorScheme;
    final bytes = _imageBytes;
    if (bytes != null) {
      return Semantics(
        label: 'ESP32 板载摄像头画面',
        image: true,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: Image.memory(
            bytes,
            key: const Key('camera_snapshot_image'),
            width: 240,
            height: 240,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            errorBuilder: (context, error, stackTrace) => Container(
              width: 240,
              height: 240,
              alignment: Alignment.center,
              padding: const EdgeInsets.all(16),
              color: cs.surfaceContainerHighest,
              child: const Text('画面数据无法显示，请点“刷新一张”。'),
            ),
          ),
        ),
      );
    }
    if (_error != null) {
      return ErrorView(
        title: '暂时看不到摄像头画面',
        message: _error!,
        onRetry: () => _fetchFrame(manual: true),
      );
    }
    return Container(
      width: 240,
      height: 240,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      alignment: Alignment.center,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 32,
              height: 32,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                color: cs.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '正在从电脑网关读取开发板画面…',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final updated = _updatedAt;
    final pauseDisabled = _lifecyclePaused;

    return Scaffold(
      appBar: AppBar(title: const Text('ESP32 实时预览')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            InfoCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '板载摄像头',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      _buildStatus(theme),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '网关：${widget.appState.baseUrl}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Center(child: _buildImage(theme)),
                  if (_loading && _imageBytes != null) ...<Widget>[
                    const SizedBox(height: 8),
                    const Center(child: LinearProgressIndicator()),
                  ],
                  if (_error != null && _imageBytes != null) ...<Widget>[
                    const SizedBox(height: 12),
                    BannerMessage(
                      icon: Icons.warning_amber_rounded,
                      text: '本次刷新失败，先保留上一次画面：$_error',
                      background: cs.errorContainer,
                      foreground: cs.onErrorContainer,
                    ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    updated == null
                        ? (_error == null ? '正在获取第一张画面…' : '还没有收到过画面')
                        : '最近更新：${_clock(updated)} · 每张完成后约 ${CameraPreviewPage.refreshInterval.inSeconds} 秒再取下一张',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: OutlinedButton.icon(
                          key: const Key('camera_refresh_button'),
                          onPressed: _loading
                              ? null
                              : () => _fetchFrame(manual: true),
                          icon: const Icon(Icons.refresh),
                          label: const Text('刷新一张'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton.tonalIcon(
                          key: const Key('camera_pause_button'),
                          onPressed: pauseDisabled ? null : _togglePaused,
                          icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
                          label: Text(_paused ? '继续预览' : '暂停刷新'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '按需预览：默认关闭，只在打开本页时取图；离开页面或 App 切到后台会停止。'
                    '这里不会调用识药模型，也不会改变人脸识别记录。画面需要电脑网关和开发板都在线。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
