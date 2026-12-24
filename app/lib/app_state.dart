import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api/api_client.dart';
import 'models.dart';
import 'utils/format_utils.dart';

/// 全局应用状态：网关地址 + 当前用药人（shared_preferences 持久化）+ 唯一的 [ApiClient]。
///
/// 多用户：启动时读取本机保存的当前 user_id，并在后台请求 GET /api/users。
/// 如果网关是旧版（没有 /api/users）或暂时连不上，则回退到默认/上次保存的用药人，
/// 不阻塞启动、不抛异常，原有单用户流程继续可用。
class AppState extends ChangeNotifier {
  AppState({ApiClient? api})
    : _api = api ?? ApiClient(baseUrl: kDefaultBaseUrl);

  static const String prefsKey = 'gateway_base_url';
  static const String userPrefsKey = 'current_user_id';

  final ApiClient _api;
  String _baseUrl = kDefaultBaseUrl;
  bool _prefsAvailable = true;

  List<UserInfo> _users = const <UserInfo>[];
  int _currentUserId = ApiClient.defaultUserId;
  bool _usersLoading = false;
  bool _usersFromGateway = false;
  String? _usersError;

  ApiClient get api => _api;

  String get baseUrl => _baseUrl;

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
    } catch (_) {
      // 插件不可用时退回内存保存（默认地址/默认用药人），不影响使用。
      _prefsAvailable = false;
    }
    if (savedUserId != null && savedUserId > 0) {
      _currentUserId = savedUserId;
    }
    _api.userId = _currentUserId;
    notifyListeners();
    // 不 await：断网/旧版网关时不会拖慢启动；失败会回退默认用户。
    unawaited(refreshUsers(reconcile: true));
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
