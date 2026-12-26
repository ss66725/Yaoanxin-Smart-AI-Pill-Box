import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api/api_client.dart';
import 'models.dart';
import 'services/reminder_notification_service.dart';
import 'utils/format_utils.dart';

/// 全局应用状态：网关地址 + 当前用药人（shared_preferences 持久化）+ 唯一的 [ApiClient]。
///
/// 多用户：启动时读取本机保存的当前 user_id，并在后台请求 GET /api/users。
/// 如果网关是旧版（没有 /api/users）或暂时连不上，则回退到默认/上次保存的用药人，
/// 不阻塞启动、不抛异常，原有单用户流程继续可用。
class AppState extends ChangeNotifier {
  AppState({ApiClient? api, ReminderNotificationBackend? notifications})
    : _api = api ?? ApiClient(baseUrl: kDefaultBaseUrl),
      _notifications = notifications ?? const NoopReminderNotificationBackend();

  static const String prefsKey = 'gateway_base_url';
  static const String userPrefsKey = 'current_user_id';
  static const String notifiedReminderPrefsKey = 'notified_due_reminder_ids';
  static const String notifiedEventPrefsKey = 'notified_med_event_ids';
  static const String notifiedEnvAlertPrefsKey = 'notified_env_alert_id';

  /// 最多记住多少条已通知的 reminder id（Set 按插入序淘汰最早的，避免无限增长）。
  static const int maxNotifiedReminderIds = 300;

  final ApiClient _api;
  final ReminderNotificationBackend _notifications;
  final Set<int> _notifiedReminderIds = <int>{};
  final Set<int> _notifiedEventIds = <int>{};
  bool _syncingReminderNotifications = false;
  bool _syncingEventNotifications = false;
  int _lastNotifiedEnvAlertId = 0;
  Future<void>? _notificationsReady;
  int _missedGraceSeconds = 600;
  Set<String> _scheduledDueKeys = <String>{};
  Set<String> _scheduledFollowUpKeys = <String>{};
  bool _exactAlarmAllowed = true;
  String? _lastScheduleSignature;
  bool _syncingDoseSchedules = false;
  List<Medicine> _lastScheduledMedicines = const <Medicine>[];

  /// 是否每 3 秒轮询一次 dashboard 来补发本地通知：
  /// 首页由 HomePage 轮询；切到其他 tab 后由 RootShell 接力调用
  /// [pollDashboardForNotifications]（本类不直接持有定时器）。
  /// 测试里默认关闭（避免挂起的周期定时器）；main.dart 的正式启动设为 true。
  bool autoRefreshEnabled = false;
  String _baseUrl = kDefaultBaseUrl;
  bool _prefsAvailable = true;

  List<UserInfo> _users = const <UserInfo>[];
  int _currentUserId = ApiClient.defaultUserId;
  bool _usersLoading = false;
  bool _usersFromGateway = false;
  String? _usersError;
  Map<int, String> _slotNames = Map<int, String>.of(kDefaultSlotNames);

  ApiClient get api => _api;

  String get baseUrl => _baseUrl;

  /// 全局仓位名称（1/2/3）；首页 dashboard 带回最新值，旧网关时用默认 左/中/右仓。
  Map<int, String> get slotNames => _slotNames;

  String slotName(int slot) => slotDisplayName(slot, _slotNames);

  /// 网关最近一次给出的“到点后多久未确认算漏服”秒数（旧网关缺省 600）。
  int get missedGraceSeconds => _missedGraceSeconds;

  /// 已成功交给 Android 系统闹钟的每日到点提醒数量（App 关闭/熄屏也会响）。
  int get scheduledDoseReminderCount => _scheduledDueKeys.length;

  /// 已成功安排的“漏服自查”系统提醒数量。
  int get scheduledFollowUpReminderCount => _scheduledFollowUpKeys.length;

  /// 精确闹钟权限是否可用；false 时后台定时提醒会降级为不精确闹钟（可能延迟）。
  bool get exactAlarmAllowed => _exactAlarmAllowed;

  /// 用 dashboard.slot_names 更新本机缓存；供添加/编辑/药品页读取最新名称。
  void applySlotNames(Map<int, String> names) {
    if (mapEquals(_slotNames, names)) return;
    _slotNames = Map<int, String>.of(names);
    notifyListeners();
  }

  /// 本机持久化（shared_preferences）是否可用；不可用时地址/当前用药人只保存在内存里。
  bool get prefsAvailable => _prefsAvailable;

  /// 当前可选的用药人；旧版网关/读取失败时至少包含一个回退用药人。
  List<UserInfo> get users => _users;

  int get currentUserId => _currentUserId;

  /// 是否正在请求 /api/users（设置页用来显示刷新进度）。
  bool get usersLoading => _usersLoading;

  /// 当前列表是否来自网关的 /api/users 成功响应（false 表示回退到本地默认用户）。
  bool get usersFromGateway => _usersFromGateway;

  /// 最近一次加载用药人失败的中文原因（成功后清空）。
  String? get usersError => _usersError;

  /// 当前用药人；列表里没有时返回本地回退对象（名字为“用药人 #id”）。
  UserInfo get currentUser {
    for (final user in _users) {
      if (user.id == _currentUserId) return user;
    }
    return _fallbackUser(_currentUserId);
  }

  static UserInfo _fallbackUser(int id) =>
      UserInfo(id: id, name: '用药人 $id', relation: '');

  /// 启动时读取上次保存的网关地址与当前用药人；用药人列表在后台加载，不阻塞启动。
  Future<void> load() async {
    int? savedUserId;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(prefsKey);
      if (saved != null && saved.trim().isNotEmpty) {
        final normalized = normalizeBaseUrl(saved);
        _baseUrl = normalized;
        _api.baseUrl = normalized;
      }
      savedUserId = prefs.getInt(userPrefsKey);
      final savedNotified =
          prefs.getStringList(notifiedReminderPrefsKey) ?? const <String>[];
      _notifiedReminderIds.addAll(
        savedNotified
            .map(int.tryParse)
            .whereType<int>()
            .where((int id) => id > 0),
      );
      final savedEvents =
          prefs.getStringList(notifiedEventPrefsKey) ?? const <String>[];
      _notifiedEventIds.addAll(
        savedEvents
            .map(int.tryParse)
            .whereType<int>()
            .where((int id) => id > 0),
      );
      _lastNotifiedEnvAlertId = prefs.getInt(notifiedEnvAlertPrefsKey) ?? 0;
    } catch (_) {
      // 插件不可用时退回内存保存（默认地址/默认用药人），不影响使用。
      _prefsAvailable = false;
    }
    if (savedUserId != null && savedUserId > 0) {
      _currentUserId = savedUserId;
    }
    _api.userId = _currentUserId;
    notifyListeners();
    // 通知插件初始化/权限请求失败不影响 App 启动；Android 13+ 首次启动会请求通知权限。
    // 保存这个 Future：首页 3 秒轮询可能先于插件初始化完成；同步通知前先等它就绪，
    // 避免第一条到点提醒因 _initialized=false 被跳过。
    _notificationsReady = _initNotifications();
    // 不 await：断网/旧版网关时不会拖慢启动；失败会回退默认用户。
    unawaited(refreshUsers(reconcile: true));
  }

  Future<void> _initNotifications() async {
    try {
      await _notifications.initialize();
    } catch (e) {
      debugPrint('初始化本地通知失败（不影响 App 其他功能）：$e');
    }
  }

  bool _pollingDashboard = false;

  /// 切到药品/记录/设置等非首页 tab 时由 RootShell 每 3 秒调用：
  /// 只拉 dashboard 并同步到点提醒、服药动态、环境异常三类本地通知，
  /// 不更新首页界面。这样用户不在首页时仍然不会错过提醒；
  /// App 完全关闭/被系统冻结时仍不会执行（不是远程推送）。
  Future<void> pollDashboardForNotifications() async {
    if (!autoRefreshEnabled || _pollingDashboard) return;
    _pollingDashboard = true;
    try {
      final DashboardData data = await _api.fetchDashboard();
      final bool graceChanged = _applyMissedGraceSeconds(
        data.missedGraceSeconds,
      );
      if (graceChanged && _lastScheduledMedicines.isNotEmpty) {
        await syncScheduledDoseReminders(_lastScheduledMedicines);
      }
      await syncDueReminderNotifications(data.dueReminders);
      await syncEventNotifications(data.todayEvents);
      await syncEnvironmentAlertNotification(
        data.environment,
        data.environmentAlerts,
      );
    } catch (e) {
      debugPrint('后台轮询提醒通知失败（不影响当前页面）：$e');
    } finally {
      _pollingDashboard = false;
    }
  }

  /// 保存 dashboard 里的漏服宽限期（秒）；返回是否发生变化。
  bool _applyMissedGraceSeconds(int seconds) {
    final int safe = seconds.clamp(0, 86400).toInt();
    if (safe == _missedGraceSeconds) return false;
    _missedGraceSeconds = safe;
    return true;
  }

  /// 供 Home 等拿到 dashboard 后调用，确保漏服宽限期与 dashboard 一致。
  void applyMissedGraceSeconds(int seconds) {
    _applyMissedGraceSeconds(seconds);
  }

  String _doseScheduleSignature(List<ScheduledDoseReminder> reminders) {
    final String body = reminders
        .map(
          (ScheduledDoseReminder r) =>
              '${r.key}|${r.dailyId}|${r.followUpId}|${r.medicineName}|${r.usage}|${r.missedGraceSeconds}',
        )
        .join('\n');
    return '$currentUserId\n$body';
  }

  /// 把当前用药人的「每日到点 + 漏服自查」计划交给 Android 系统闹钟。
  ///
  /// - 由 HomePage 拿到药品列表、MedicinesPage 增删改/启停后调用；
  /// - 计划未变（签名相同）不重复调度；编辑时间/药品/宽限期后自动整体替换；
  /// - 成功后记录已覆盖的 `medicineId|HH:MM`，避免 App 在前台轮询时与系统通知重复；
  /// - 插件失败不影响 App，下一次刷新/点设置页“重新安排”会重试。
  Future<void> syncScheduledDoseReminders(List<Medicine> medicines) async {
    final Future<void>? ready = _notificationsReady;
    if (ready != null) await ready;
    if (_syncingDoseSchedules) return;
    final List<ScheduledDoseReminder> reminders = buildScheduledDoseReminders(
      medicines,
      missedGraceSeconds: _missedGraceSeconds,
    );
    final String signature = _doseScheduleSignature(reminders);
    _lastScheduledMedicines = List<Medicine>.of(medicines);
    if (signature == _lastScheduleSignature) return;
    final ScheduledDoseNotificationBackend? backend =
        _notifications is ScheduledDoseNotificationBackend
        ? _notifications as ScheduledDoseNotificationBackend
        : null;
    if (backend == null) {
      _scheduledDueKeys = <String>{};
      _scheduledFollowUpKeys = <String>{};
      _lastScheduleSignature = signature;
      return;
    }
    _syncingDoseSchedules = true;
    try {
      final ScheduledReminderSyncResult result = await backend
          .syncScheduledDoseReminders(reminders);
      _scheduledDueKeys = Set<String>.of(result.dueKeys);
      _scheduledFollowUpKeys = Set<String>.of(result.followUpKeys);
      _exactAlarmAllowed = result.exactAlarmAllowed;
      _lastScheduleSignature = signature;
      notifyListeners();
    } catch (e) {
      debugPrint('安排后台系统提醒失败（不影响 App）：$e');
      _lastScheduleSignature = null;
    } finally {
      _syncingDoseSchedules = false;
    }
  }

  /// 设置页“重新安排后台提醒”：重新拉药品并强制重排系统闹钟，返回到点提醒数量。
  Future<int> refreshScheduledDoseReminders() async {
    final Future<void>? ready = _notificationsReady;
    if (ready != null) await ready;
    try {
      final List<Medicine> medicines = await _api.fetchMedicines();
      _lastScheduleSignature = null;
      await syncScheduledDoseReminders(medicines);
      return _scheduledDueKeys.length;
    } catch (e) {
      debugPrint('重新安排后台系统提醒失败：$e');
      return _scheduledDueKeys.length;
    }
  }

  /// 设置页“后台提醒权限”：请求通知权限；若精确闹钟不可用则请求精确闹钟权限。
  Future<bool> requestBackgroundReminderPermissions() async {
    final Future<void>? ready = _notificationsReady;
    if (ready != null) await ready;
    final ScheduledDoseNotificationBackend? backend =
        _notifications is ScheduledDoseNotificationBackend
        ? _notifications as ScheduledDoseNotificationBackend
        : null;
    if (backend == null) return true;
    try {
      final bool ok = await backend.requestBackgroundReminderPermissions();
      _exactAlarmAllowed = ok;
      notifyListeners();
      return ok;
    } catch (e) {
      debugPrint('请求后台提醒权限失败：$e');
      return false;
    }
  }

  bool _coveredByScheduledDue(DueReminder reminder) {
    final int? mid = reminder.medicineId;
    final String time = reminder.timeLabel;
    if (mid == null || time.isEmpty) return false;
    return _scheduledDueKeys.contains('$mid|$time');
  }

  bool _coveredByScheduledFollowUp(EventRecord event) {
    final int? mid = event.medicineId;
    if (mid == null) return false;
    final String time = eventNotificationTime(event);
    if (time.isEmpty) return false;
    return _scheduledFollowUpKeys.contains('$mid|$time');
  }

  /// 首页拿到 dashboard.due_reminders 后调用：只对“新的 pending 且 id>0”的提醒发本地通知。
  ///
  /// - 同一 reminder id 只通知一次；成功发送的 id 持久化到 shared_preferences，重启后也不重复；
  /// - 这只是 App 运行时检查 dashboard 后发的**本地通知**，不是远程推送；App 完全关闭时不会响；
  /// - 通知失败不抛出、不影响首页；失败的那条下轮刷新仍可重试。
  Future<void> syncDueReminderNotifications(List<DueReminder> reminders) async {
    final Future<void>? ready = _notificationsReady;
    if (ready != null) await ready;
    if (_syncingReminderNotifications) return;
    final List<DueReminder> fresh = reminders
        .where(
          (DueReminder r) =>
              r.isPending &&
              r.id > 0 &&
              !_notifiedReminderIds.contains(r.id) &&
              // 系统闹钟已经安排了同一药/时间的到点提醒：App 在前台时不再重复弹一条。
              !_coveredByScheduledDue(r),
        )
        .toList(growable: false);
    if (fresh.isEmpty) return;
    _syncingReminderNotifications = true;
    try {
      final List<int> shown = <int>[];
      for (final DueReminder reminder in fresh) {
        try {
          if (await _notifications.showDueReminder(reminder)) {
            shown.add(reminder.id);
          }
        } catch (e) {
          debugPrint('发送本地提醒通知失败（不影响 App）：$e');
        }
      }
      if (shown.isEmpty) return;
      _notifiedReminderIds.addAll(shown);
      while (_notifiedReminderIds.length > maxNotifiedReminderIds) {
        _notifiedReminderIds.remove(_notifiedReminderIds.first);
      }
      await _persistNotifiedReminderIds();
    } finally {
      _syncingReminderNotifications = false;
    }
  }

  /// 首页拿到 dashboard.today_events 后调用：
  /// 对新出现的 taken（已服用）/ missed（漏服）事件发本地通知（每条事件只通知一次）。
  ///
  /// 这只是 App 运行时轮询 dashboard 后发的**本地通知**，不是远程推送；App 完全关闭时不会响。
  /// 通知失败不抛出、不影响首页；失败的那条下轮刷新仍可重试（不会记为已通知）。
  Future<void> syncEventNotifications(List<EventRecord> events) async {
    final Future<void>? ready = _notificationsReady;
    if (ready != null) await ready;
    if (_syncingEventNotifications) return;
    final List<EventRecord> fresh = events
        .where(
          (EventRecord e) =>
              (e.type == 'taken' || e.type == 'missed') &&
              e.id > 0 &&
              !_notifiedEventIds.contains(e.id) &&
              // 系统闹钟已经安排了同药/时间的漏服自查：不重复弹 server 的 missed 通知。
              !(e.type == 'missed' && _coveredByScheduledFollowUp(e)),
        )
        .toList(growable: false);
    if (fresh.isEmpty) return;
    _syncingEventNotifications = true;
    try {
      final List<int> shown = <int>[];
      for (final EventRecord event in fresh) {
        try {
          final bool ok = event.type == 'taken'
              ? await _notifications.showTakenEvent(event)
              : await _notifications.showMissedEvent(event);
          if (ok) shown.add(event.id);
        } catch (e) {
          debugPrint('发送服药动态通知失败（不影响 App）：$e');
        }
      }
      if (shown.isEmpty) return;
      _notifiedEventIds.addAll(shown);
      while (_notifiedEventIds.length > maxNotifiedReminderIds) {
        _notifiedEventIds.remove(_notifiedEventIds.first);
      }
      try {
        final prefs = await SharedPreferences.getInstance();
        final ok = await prefs.setStringList(
          notifiedEventPrefsKey,
          _notifiedEventIds
              .map((int id) => id.toString())
              .toList(growable: false),
        );
        if (!ok) _prefsAvailable = false;
      } catch (_) {
        _prefsAvailable = false;
      }
    } finally {
      _syncingEventNotifications = false;
    }
  }

  /// 首页拿到 dashboard.environment / environment_alerts 后调用：
  /// 当前处于越界状态（environment.alert=true）且出现了新的 alert id 时，发一条本地告警通知。
  ///
  /// - 只在“alert”状态通知；已恢复（alert=false 或 kind=recovered）不通知；
  /// - 同一个环境告警 id 只通知一次，持久化到 shared_preferences，重启不重复；
  /// - 持续越界期间每 3 秒轮询不会重复弹；恢复正常后再次越界会产生新 id，才会再通知；
  /// - 仍是 App 运行时轮询 dashboard 得到的**本地通知**，App 被杀掉时不会响。
  Future<void> syncEnvironmentAlertNotification(
    EnvironmentStatus? environment,
    List<EnvironmentAlert> alerts,
  ) async {
    final Future<void>? ready = _notificationsReady;
    if (ready != null) await ready;
    if (environment == null || !environment.alert) return;
    int latestAlertId = 0;
    for (final EnvironmentAlert alert in alerts) {
      if (!alert.isRecovered && alert.id > latestAlertId) {
        latestAlertId = alert.id;
      }
    }
    if (latestAlertId <= 0 || latestAlertId <= _lastNotifiedEnvAlertId) return;
    try {
      final bool ok = await _notifications.showEnvironmentAlert(
        environment,
        latestAlertId,
      );
      if (!ok) return;
      _lastNotifiedEnvAlertId = latestAlertId;
      try {
        final prefs = await SharedPreferences.getInstance();
        final saved = await prefs.setInt(
          notifiedEnvAlertPrefsKey,
          latestAlertId,
        );
        if (!saved) _prefsAvailable = false;
      } catch (_) {
        _prefsAvailable = false;
      }
    } catch (e) {
      debugPrint('发送环境告警通知失败（不影响 App）：$e');
    }
  }

  /// 用户确认（ack）提醒后取消对应系统通知；失败也不抛出。
  Future<void> cancelReminderNotification(int reminderId) async {
    try {
      await _notifications.cancelReminder(reminderId);
    } catch (e) {
      debugPrint('取消本地提醒通知失败（不影响 App）：$e');
    }
  }

  Future<void> _persistNotifiedReminderIds() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ok = await prefs.setStringList(
        notifiedReminderPrefsKey,
        _notifiedReminderIds
            .map((int id) => id.toString())
            .toList(growable: false),
      );
      if (!ok) _prefsAvailable = false;
    } catch (_) {
      _prefsAvailable = false;
    }
  }

  /// 保存网关地址：先更新内存并立即生效，再尝试写入 shared_preferences。
  /// 返回 (baseUrl: 规范化后的地址, persisted: 是否已持久化)。
  Future<({String baseUrl, bool persisted})> saveBaseUrl(String raw) async {
    final normalized = normalizeBaseUrl(raw);
    _baseUrl = normalized;
    _api.baseUrl = normalized;
    notifyListeners();

    var persisted = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      persisted = await prefs.setString(prefsKey, normalized);
      if (!persisted) {
        _prefsAvailable = false;
      }
    } catch (_) {
      persisted = false;
      _prefsAvailable = false;
    }
    return (baseUrl: normalized, persisted: persisted);
  }

  /// 请求 GET /api/users。
  ///
  /// - [reconcile] 为 true（启动加载）时，如果保存的 user_id 不在列表里，自动回退到
  ///   id=1 的用户（没有则第一个）并持久化；
  /// - 返回是否成功读取到非空的用药人列表；失败原因放在 [usersError]，不会抛出。
  Future<bool> refreshUsers({bool reconcile = false}) async {
    _usersLoading = true;
    _usersError = null;
    notifyListeners();
    try {
      final fetched = (await _api.fetchUsers())
          .where((UserInfo u) => u.id > 0)
          .toList(growable: false);
      if (fetched.isEmpty) {
        _users = <UserInfo>[_fallbackUser(_currentUserId)];
        _usersFromGateway = false;
        _usersError = '网关没有返回任何用药人，已回退到当前用药人。';
        _usersLoading = false;
        notifyListeners();
        return false;
      }
      _users = fetched;
      _usersFromGateway = true;
      _usersError = null;
      if (reconcile && !fetched.any((UserInfo u) => u.id == _currentUserId)) {
        final preferred = fetched.firstWhere(
          (UserInfo u) => u.id == ApiClient.defaultUserId,
          orElse: () => fetched.first,
        );
        _currentUserId = preferred.id;
        _api.userId = preferred.id;
        await _writeCurrentUserId();
      }
      _usersLoading = false;
      notifyListeners();
      return true;
    } catch (e) {
      _usersLoading = false;
      _usersError = e is ApiException ? e.message : '加载用药人失败：$e';
      // 刷新失败时保留上次成功加载的列表；首次加载失败则回退到当前用药人。
      if (_users.isEmpty) {
        _users = <UserInfo>[_fallbackUser(_currentUserId)];
        _usersFromGateway = false;
      }
      notifyListeners();
      return false;
    }
  }

  /// 切换当前用药人：同步更新 ApiClient.userId，并持久化 current_user_id。
  Future<void> selectUser(int id) async {
    if (id <= 0) return;
    if (_currentUserId == id) return;
    if (!_users.any((UserInfo u) => u.id == id)) {
      // 刚新增的用户可能正好被一次更早发出的用户列表刷新覆盖；先补一个占位项，
      // 等下次刷新再替换成网关返回的真实姓名，避免切换静默失败。
      _users = <UserInfo>[..._users, _fallbackUser(id)];
    }
    _currentUserId = id;
    _api.userId = id;
    notifyListeners();
    await _writeCurrentUserId();
  }

  /// 新增用药人（POST /api/users），成功后加入列表但**不自动切换**；
  /// 调用方随后调用 [selectUser] 才会切换。失败抛出 [ApiException] 供页面提示。
  Future<UserInfo> addUser({required String name, String relation = ''}) async {
    final created = await _api.createUser(
      name: name.trim(),
      relation: relation.trim(),
    );
    if (created.id <= 0) {
      throw ApiException('新增用药人失败：网关返回的用药人 id 无效。');
    }
    if (_usersFromGateway) {
      _users = <UserInfo>[
        for (final user in _users)
          if (user.id != created.id) user,
        created,
      ];
    } else {
      // 之前是回退列表：用真实接口返回的结果替换回退占位项。
      _users = <UserInfo>[created];
      _usersFromGateway = true;
    }
    _usersError = null;
    notifyListeners();
    return created;
  }

  Future<bool> _writeCurrentUserId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ok = await prefs.setInt(userPrefsKey, _currentUserId);
      if (!ok) _prefsAvailable = false;
      return ok;
    } catch (_) {
      _prefsAvailable = false;
      return false;
    }
  }
}
