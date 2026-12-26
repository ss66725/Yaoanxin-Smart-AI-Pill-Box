import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../utils/format_utils.dart';
import '../widgets/state_views.dart';

/// AI 对话页固定提示（不是医生）。
const String kChatDisclaimer = 'AI 只是用药提醒与记录助手，不是医生，不做诊断/剂量建议。';

/// AI 对话页（发送仅文字）：显示当前用药人、历史消息与来源标签，发送调用 POST /api/chat。
/// 历史消息的 `source=voice`（例如设备语音提问）显示“语音提问/语音回复”标签；
/// 本版本在手机端不接麦克风/触摸硬件，也不做诊断或剂量建议。
class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.appState});

  final AppState appState;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();

  late final int _userId;
  late final String _userName;

  List<ChatMessage> _messages = const <ChatMessage>[];
  bool _loading = true;
  bool _sending = false;
  bool _clearing = false;
  String? _error;
  String? _sendError;
  String? _lastFailedText;
  int _tempId = -1;

  @override
  void initState() {
    super.initState();
    _userId = widget.appState.currentUserId;
    _userName = widget.appState.currentUser.displayName;
    _load();
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      _scrollCtrl.animateTo(
        _scrollCtrl.position.maxScrollExtent,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  // ---------------------------------------------------------------------------
  // 历史消息：GET /api/chat/messages?user_id=&limit=100
  // ---------------------------------------------------------------------------

  Future<bool> _load({bool showSpinner = true}) async {
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final items = await widget.appState.api.fetchChatMessages(limit: 100);
      if (!mounted) return false;
      setState(() {
        _messages = items;
        _loading = false;
        _error = null;
      });
      _scrollToBottom();
      return true;
    } on ApiException catch (e) {
      if (!mounted) return false;
      setState(() {
        _loading = false;
        _error = e.message;
      });
      return false;
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        _loading = false;
        _error = '加载 AI 对话失败：$e';
      });
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // 发送：POST /api/chat（body 含 user_id）
  // ---------------------------------------------------------------------------

  Future<void> _send({String? retryText}) async {
    if (_sending || _clearing) return;
    final text = (retryText ?? _inputCtrl.text).trim();
    if (text.isEmpty) {
      setState(() => _sendError = '请输入要发送的内容');
      return;
    }
    setState(() {
      _sending = true;
      _sendError = null;
      _lastFailedText = null;
    });
    if (retryText == null) {
      _inputCtrl.clear();
    }
    try {
      final reply = await widget.appState.api.sendChatMessage(text);
      if (!mounted) return;
      final now = DateTime.now().toIso8601String();
      final localUser = ChatMessage(
        id: reply.userMessageId ?? _tempId--,
        userId: _userId,
        role: 'user',
        content: text,
        createdAt: now,
        source: 'text',
      );
      final localAssistant = ChatMessage(
        id: reply.assistantMessageId ?? _tempId--,
        userId: _userId,
        role: 'assistant',
        content: reply.reply.trim().isEmpty ? '（AI 没有返回内容，请稍后重试）' : reply.reply,
        createdAt: now,
        source: 'text',
      );
      setState(() {
        _sending = false;
        _messages = <ChatMessage>[..._messages, localUser, localAssistant];
        _error = null;
      });
      _scrollToBottom();
      // 后台重新拉取历史，使消息 id/顺序与网关一致；失败时保留刚追加的本地消息。
      unawaited(_load(showSpinner: false));
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sendError = e.message;
        _lastFailedText = text;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sendError = '发送失败：$e';
        _lastFailedText = text;
      });
    }
  }

  // ---------------------------------------------------------------------------
  // 清空：DELETE /api/chat/messages?user_id=
  // ---------------------------------------------------------------------------

  Future<void> _clear() async {
    if (_sending || _clearing) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('清空对话？'),
        content: Text(
          '将删除当前用药人（$_userName）的全部对话记录，由网关执行 DELETE /api/chat/messages。\n\n清空后不可恢复，但不会影响药品和服药记录。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() {
      _clearing = true;
      _sendError = null;
    });
    try {
      final cleared = await widget.appState.api.clearChatMessages();
      if (!mounted) return;
      setState(() {
        _clearing = false;
        _messages = const <ChatMessage>[];
        _error = null;
      });
      _showSnack('已清空 $cleared 条对话记录');
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _clearing = false);
      _showSnack('清空失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _clearing = false);
      _showSnack('清空失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final busy = _sending || _clearing;

    return Scaffold(
      appBar: AppBar(
        title: const Text('AI 对话'),
        actions: <Widget>[
          IconButton(
            key: const Key('chat_refresh_button'),
            tooltip: '刷新对话',
            onPressed: (_loading || busy)
                ? null
                : () => _load(showSpinner: _messages.isEmpty),
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            key: const Key('chat_clear_button'),
            tooltip: '清空对话',
            onPressed: (_loading || busy || _messages.isEmpty) ? null : _clear,
            icon: _clearing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.delete_sweep_outlined),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            // 固定顶部：当前用药人 + 安全边界提示（不随消息滚动）。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(Icons.person_outline, size: 18, color: cs.primary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '当前用药人：$_userName（user_id=$_userId）',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const BannerMessage(
                    key: Key('chat_disclaimer'),
                    icon: Icons.health_and_safety_outlined,
                    text: kChatDisclaimer,
                  ),
                ],
              ),
            ),
            if (_loading && _messages.isNotEmpty)
              const LinearProgressIndicator(minHeight: 2),
            Expanded(child: _buildMessages(theme)),
            _buildComposer(theme),
          ],
        ),
      ),
    );
  }

  Widget _buildMessages(ThemeData theme) {
    final cs = theme.colorScheme;
    if (_loading && _messages.isEmpty) {
      return const LoadingView(message: '正在加载对话记录…');
    }
    if (_error != null && _messages.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          ErrorView(
            title: '无法加载 AI 对话',
            message: _errorWithHint(),
            onRetry: () => _load(),
            retryLabel: '重试',
          ),
        ],
      );
    }

    final Widget list;
    if (_messages.isEmpty) {
      list = ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          EmptyView(
            icon: Icons.chat_bubble_outline,
            title: '还没有对话',
            message: '可以输入文字，让助手帮你回顾用药提醒与记录情况。',
          ),
        ],
      );
    } else {
      list = ListView.builder(
        controller: _scrollCtrl,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        itemCount: _messages.length + (_sending ? 1 : 0),
        itemBuilder: (BuildContext context, int index) {
          if (index >= _messages.length) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: <Widget>[
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'AI 正在回复…',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            );
          }
          return _buildBubble(theme, _messages[index]);
        },
      );
    }

    return Column(
      children: <Widget>[
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: BannerMessage(
              icon: Icons.error_outline,
              text: '刷新失败（显示的是上次对话）：$_error',
              background: cs.errorContainer,
              foreground: cs.onErrorContainer,
              action: TextButton(
                onPressed: () => _load(showSpinner: false),
                child: const Text('重试'),
              ),
            ),
          ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () => _load(showSpinner: false),
            child: list,
          ),
        ),
      ],
    );
  }

  /// 旧版网关（没有 /api/chat/messages，返回 404）时给一句升级提示。
  String _errorWithHint() {
    final String error = _error ?? '';
    if (error.contains('HTTP 404')) {
      return '$error\n\n当前网关可能为旧版（v0.1），不支持 AI 对话接口；请升级网关后重试，其他页面仍可使用。';
    }
    return error;
  }

  Widget _buildBubble(ThemeData theme, ChatMessage message) {
    final cs = theme.colorScheme;
    final isUser = message.isUser;
    final bg = isUser ? cs.primaryContainer : cs.surfaceContainerHighest;
    final fg = isUser ? cs.onPrimaryContainer : cs.onSurface;
    final nameColor = isUser ? cs.onPrimaryContainer : cs.onSurfaceVariant;
    final voiceBg = isUser ? cs.primary : cs.secondaryContainer;
    final voiceFg = isUser ? cs.onPrimary : cs.onSecondaryContainer;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        mainAxisAlignment: isUser
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (!isUser) ...<Widget>[
            CircleAvatar(
              radius: 14,
              backgroundColor: cs.secondaryContainer,
              child: Icon(
                Icons.auto_awesome,
                size: 16,
                color: cs.onSecondaryContainer,
              ),
            ),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Container(
              key: Key('chat_message_${message.id}'),
              constraints: BoxConstraints(
                maxWidth: MediaQuery.of(context).size.width * 0.76,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(16),
                  topRight: const Radius.circular(16),
                  bottomLeft: Radius.circular(isUser ? 16 : 4),
                  bottomRight: Radius.circular(isUser ? 4 : 16),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 6,
                    runSpacing: 2,
                    children: <Widget>[
                      Text(
                        isUser ? '我' : 'AI 助手',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: nameColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (message.isVoice)
                        Container(
                          key: Key('chat_voice_label_${message.id}'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: voiceBg,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                isUser
                                    ? Icons.mic_rounded
                                    : Icons.record_voice_over_rounded,
                                size: 12,
                                color: voiceFg,
                              ),
                              const SizedBox(width: 3),
                              Text(
                                message.voiceLabel,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: voiceFg,
                                  fontWeight: FontWeight.w600,
                                  height: 1.1,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    message.content,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: fg,
                      height: 1.45,
                    ),
                  ),
                  if ((message.createdAt ?? '').trim().isNotEmpty) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      formatDateTime(message.createdAt),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: isUser
                            ? cs.onPrimaryContainer.withValues(alpha: 0.75)
                            : cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (isUser) ...<Widget>[
            const SizedBox(width: 8),
            CircleAvatar(
              radius: 14,
              backgroundColor: cs.primary,
              child: Icon(Icons.person, size: 16, color: cs.onPrimary),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildComposer(ThemeData theme) {
    final cs = theme.colorScheme;
    final busy = _sending || _clearing;
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(top: BorderSide(color: cs.outlineVariant)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_sendError != null)
            Padding(
              padding: const EdgeInsets.only(right: 4, bottom: 8),
              child: BannerMessage(
                icon: Icons.error_outline,
                text: '发送失败：$_sendError',
                background: cs.errorContainer,
                foreground: cs.onErrorContainer,
                action: _lastFailedText == null
                    ? null
                    : TextButton(
                        key: const Key('chat_retry_send_button'),
                        onPressed: busy
                            ? null
                            : () => _send(retryText: _lastFailedText),
                        child: const Text('重试'),
                      ),
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('chat_input_field'),
                  controller: _inputCtrl,
                  enabled: !busy,
                  minLines: 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) {
                    if (!_sending && !_clearing) _send();
                  },
                  decoration: const InputDecoration(
                    hintText: '输入消息，例如：今天吃药了吗？',
                    isDense: true,
                    prefixIcon: Icon(Icons.chat_outlined),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton.filled(
                key: const Key('chat_send_button'),
                tooltip: '发送',
                onPressed: busy ? null : () => _send(),
                icon: _sending
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
