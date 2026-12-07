import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'dart:convert';
import '../model/api_action.dart';
import '../model/category.dart';
import '../model/device.dart';
import '../model/points.dart';
import '../model/reward.dart';
import '../model/role.dart';
import '../model/user.dart';
import '../model/auth.dart';
import '../model/simple.dart';
import '../model/apierr.dart';

class ApiRes<T, E> {
  final T? data;
  final E? error;
  final bool isError;

  ApiRes.success(this.data) : error = null, isError = false;
  ApiRes.error(this.error) : data = null, isError = true;
}

/// Thrown when the server no longer recognizes this device's token, i.e. the device was removed
class DeviceRemovedException implements Exception {
  @override
  String toString() => 'This device was removed from the server';
}

/// A JWT, who it was issued to and when it expires
class _Jwt {
  final String token;
  final int? subject;  // User or device ID
  final int expiresAt; // Seconds since epoch

  _Jwt(this.token, this.subject, this.expiresAt);

  /// Parse the subject and expiry out of the token's payload
  static _Jwt? parse(String token) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) return null;
      final payload = utf8.decode(base64Url.decode(base64Url.normalize(parts[1])));
      final claims = json.decode(payload) as Map<String, dynamic>;
      return _Jwt(token, claims['sub'] as int?, claims['exp'] as int);
    } catch (_) {
      return null;
    }
  }

  /// Still valid for at least the given margin
  bool validFor(Duration margin) =>
    expiresAt > (DateTime.now().add(margin).millisecondsSinceEpoch ~/ 1000);
}

class Api {
  final Dio _dio;

  // Separate client for token requests, so they bypass the auth interceptor
  final Dio _authDio;

  // Device token from pairing, exchanged for short-lived device JWTs. It rotates: every exchange
  // returns the next one and the old one stops working. Browsers don't hold it at all: the server
  // keeps it in an HttpOnly cookie (_cookieAuth) that scripts can't read.
  String? _deviceToken;
  bool _cookieAuth;
  _Jwt? _deviceJwt;

  // Admin session from entering the admin password on this device
  _Jwt? _adminJwt;

  /// Called when the server rejects this device's token, i.e. the device was removed
  void Function()? onDeviceRemoved;

  /// Called with the device's next token after every exchange, to save it before it's used
  Future<void> Function(String token)? onDeviceTokenRotated;

  // Auth endpoints that set their own Authorization header
  static const _tokenPaths = {'/api/health', '/api/setup', '/api/devices/pair', '/api/devices/token'};

  // Constructor
  Api({ String? baseUrl, String? deviceToken, bool cookieAuth = false })
   : _dio = Dio(), _authDio = Dio(), _deviceToken = deviceToken, _cookieAuth = cookieAuth
  {
    if (kIsWeb) {
      const apiBase = String.fromEnvironment('API_BASE_URL', defaultValue: '');
      _dio.options.baseUrl = apiBase;
    } else {
      // For non-web, use the provided base URL or default
      _dio.options.baseUrl = baseUrl ?? 'http://localhost:8080';
    }
    _dio.options.connectTimeout = const Duration(seconds: 5);
    _dio.options.receiveTimeout = const Duration(seconds: 3);
    _authDio.options = _dio.options.copyWith();

    // Queued so that concurrent requests wait for a single token refresh
    _dio.interceptors.add(QueuedInterceptorsWrapper(
      onRequest: _authorize,
      onError: _retryUnauthorized,
    ));
  }

  // Get the base URL
  String get baseUrl => _dio.options.baseUrl;

  /// Replace the HTTP transport, for tests
  @visibleForTesting
  set httpClientAdapter(HttpClientAdapter adapter) {
    _dio.httpClientAdapter = adapter;
    _authDio.httpClientAdapter = adapter;
  }

  /// Whether this app is paired, holding a device token or (browsers) a device cookie
  bool get isPaired => _deviceToken != null || _cookieAuth;

  /// Use the given device token from now on; null forgets it
  set deviceToken(String? token) {
    _deviceToken = token;
    _deviceJwt = null;
    _adminJwt = null;
  }

  /// Use the browser's HttpOnly device cookie from now on
  set cookieAuth(bool value) {
    _cookieAuth = value;
    _deviceJwt = null;
    _adminJwt = null;
  }

  // Send the browser's cookies, also to a server on another origin (e.g. the Flutter dev server)
  static Options get _withCredentials => Options(extra: {'withCredentials': true});

  // Attach the best credential: the admin session if there is one (except for logging in, which
  // must come from the device), otherwise a device JWT, fetching a new one when needed
  Future<void> _authorize(RequestOptions options, RequestInterceptorHandler handler) async {
    if (_tokenPaths.contains(options.path)) return handler.next(options);
    try {
      final admin = _adminJwt;
      if (options.path != '/api/login' && admin != null && admin.validFor(Duration.zero)) {
        options.headers['Authorization'] = 'Bearer ${admin.token}';
      } else if (isPaired) {
        options.headers['Authorization'] = 'Bearer ${await _validDeviceJwt()}';
      }
      handler.next(options);
    } on DioException catch (e) {
      handler.reject(e);
    } catch (e) {
      handler.reject(DioException(requestOptions: options, error: e));
    }
  }

  // On a 401 the device JWT may have been rejected early; fetch a new one and retry once
  Future<void> _retryUnauthorized(DioException err, ErrorInterceptorHandler handler) async {
    final options = err.requestOptions;
    if (err.response?.statusCode != 401 || !isPaired
      || _tokenPaths.contains(options.path) || options.extra['retried'] == true)
    {
      return handler.next(err);
    }
    try {
      _deviceJwt = null;
      _adminJwt = null;
      options.headers['Authorization'] = 'Bearer ${await _validDeviceJwt()}';
      options.extra['retried'] = true;
      handler.resolve(await _authDio.fetch(options));
    } on DioException catch (e) {
      handler.next(e);
    } catch (_) {
      handler.next(err);
    }
  }

  // A device JWT valid for at least another minute, exchanging the device token for a new one
  Future<String> _validDeviceJwt() async {
    final current = _deviceJwt;
    if (current != null && current.validFor(const Duration(minutes: 1))) return current.token;

    try {
      final response = await _authDio.post('/api/devices/token', options: _deviceToken != null
        ? Options(headers: {'Authorization': 'Bearer $_deviceToken'})
        : _withCredentials);
      final data = response.data as Map<String, dynamic>;
      final jwt = _Jwt.parse(data['access_token'] as String? ?? '');
      if (jwt == null) {
        throw DioException(requestOptions: response.requestOptions, message: 'Invalid token format');
      }

      // The old token is spent; save the next one before anything else happens. If saving fails
      // the old one still works for a retry, as long as the new one is never used.
      final next = data['device_token'] as String?;
      if (next != null && _deviceToken != null) {
        await onDeviceTokenRotated?.call(next);
        _deviceToken = next;
      }
      _deviceJwt = jwt;
      return jwt.token;
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        _deviceToken = null;
        _cookieAuth = false;
        _deviceJwt = null;
        _adminJwt = null;
        onDeviceRemoved?.call();
      }
      rethrow;
    }
  }

  // Check if the user is authorized
  bool isAdminAuthorized() {
    return _adminJwt?.validFor(Duration.zero) ?? false;
  }

  /// ID of the user signed in for the admin session, if any
  int? get adminUserId => _adminJwt?.subject;

  // Deauthorize the user
  void deauthorize() {
    _adminJwt = null;
  }

  // Check the API's health
  Future<ApiRes<Simple, ApiErr>> checkHealth() async {
    return getOne<Simple>('/api/health', Simple.fromJson);
  }

  /// Whether the server requires a paired device for everything but setup, pairing and health
  /// checks, and whether it still waits to be set up with its one-time setup key
  Future<({bool authRequired, bool setupRequired})> serverInfo() async {
    final data = (await _authDio.get('/api/health')).data as Map<String, dynamic>;
    return (authRequired: data['auth_required'] == true, setupRequired: data['setup_required'] == true);
  }

  /// Set up a new server with the setup key from its log: creates the first account, which is the
  /// admin, and pairs this app as [deviceName]. Returns the device token and name like [pair];
  /// doesn't switch to them.
  Future<ApiRes<(String?, String), ApiErr>> setup({required String setupKey,
    required String username, required String password, required String deviceName}) async
  {
    try {
      final response = await _authDio.post('/api/setup', data: {
        'setup_key': setupKey,
        'username': username,
        'password': password,
        'device_name': deviceName,
        'cookie': kIsWeb,
      }, options: kIsWeb ? _withCredentials : null);
      final data = response.data as Map<String, dynamic>;
      return ApiRes.success((
        data['device_token'] as String?,
        (data['device'] as Map<String, dynamic>)['name'] as String,
      ));
    } on DioException catch (e) {
      if (e.response?.data is Map<String, dynamic>) {
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      }
      rethrow;
    }
  }

  // Update the given user's password
  // TODO: would need to check if the logged in user is an admin or the user themselves
  Future<ApiRes<void, ApiErr>> createPassword(int userId, String password) async {
    return create<void>('/api/passwords', {
      'user_id': userId,
      'password': password,
    }, null);
  }

  // Login to the API with the admin password, opening an admin session on this device
  Future<ApiRes<void, ApiErr>> login({
    required String handle, required String password
  }) async {
    try {
      final response = await _dio.post('/api/login', data: {
        'handle': handle,
        'password': password,
      });

      final login = LoginResponse.fromJson(response.data as Map<String, dynamic>);
      final jwt = _Jwt.parse(login.accessToken);
      if (jwt == null) {
        return ApiRes.error(ApiErr(message: 'Invalid token format'));
      }
      _adminJwt = jwt;
      return ApiRes.success(null);

    } catch (e) {
      if (e is DioException && e.response?.data != null) {
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      } else {
        rethrow;
      }
    }
  }

  // **********************************************************************************************
  // Devices
  // **********************************************************************************************

  /// Pair with a one-time code, returning the new device's token and name; doesn't switch to it.
  /// Browsers get no token: the server sets it as an HttpOnly cookie instead.
  Future<ApiRes<(String?, String), ApiErr>> pair(String code) async {
    try {
      final response = await _authDio.post('/api/devices/pair',
        data: {'code': code, 'cookie': kIsWeb}, options: kIsWeb ? _withCredentials : null);
      final data = response.data as Map<String, dynamic>;
      return ApiRes.success((
        data['device_token'] as String?,
        (data['device'] as Map<String, dynamic>)['name'] as String,
      ));
    } on DioException catch (e) {
      if (e.response?.data is Map<String, dynamic>) {
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      }
      rethrow;
    }
  }

  // Get all paired devices
  Future<ApiRes<List<Device>, ApiErr>> getDevices() async {
    return getAll<Device>('/api/devices', Device.fromJson);
  }

  // Create a one-time pairing code for a new device
  Future<ApiRes<PairingCode, ApiErr>> createPairingCode(String name) async {
    return create<PairingCode>('/api/devices/pairing-codes', {'name': name}, PairingCode.fromJson);
  }

  // Rename a device
  Future<ApiRes<void, ApiErr>> renameDevice(int id, String name) async {
    return update('/api/devices', id, {'name': name});
  }

  // Remove a device, revoking its access
  Future<ApiRes<void, ApiErr>> deleteDevice(int id) async {
    return delete('/api/devices', id);
  }

  // **********************************************************************************************
  // Generic methods
  // **********************************************************************************************

  // Get all resources of type T
  Future<ApiRes<List<T>, ApiErr>> getAll<T>(String path,
    T Function(Map<String, dynamic>) fromJson) async
  {
    try {
      final response = await _dio.get(path);

      // Handle null or empty response
      if (response.data == null) {
        return ApiRes.success(<T>[]);
      }

      final data = response.data as List;
      final result = <T>[];
      
      // Also explicitly check for null items in response list
      for (var item in data) {
        try {
          if (item != null && item is Map<String, dynamic>) {
            result.add(fromJson(item));
          }
        } catch (e) {
          // Skip malformed items instead of failing the entire request
          print('Warning: Skipping malformed item in $path: $e');
        }
      }
      return ApiRes.success(result);

    } catch (e) {
      if (e is DioException && e.response?.data != null) {
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      } else {
        rethrow;
      }
    }
  }

  // Get a resource of type T by id
  Future<ApiRes<T, ApiErr>> getOne<T>(String path,
    T Function(Map<String, dynamic>) fromJson) async
  {
    try {
      final response = await _dio.get(path);

      try {
        return ApiRes.success(fromJson(response.data as Map<String, dynamic>));
      } catch (e) {
        // If fromJson fails, try direct cast to T if response.data is already the right type
        if (response.data is T) {
          return ApiRes.success(response.data as T);
        }
        rethrow;
      }

    } catch (e) {
      if (e is DioException && e.response?.data != null) {
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      } else {
        rethrow;
      }
    }
  }
  // Create a user
  Future<ApiRes<T, ApiErr>> create<T>(String path, Map<String, dynamic> data,
    T Function(Map<String, dynamic>)? fromJson) async
  {
    try {
      final response = await _dio.post(path, data: data);

      if (fromJson == null) {
        return ApiRes.success(null as T);
      }
      return ApiRes.success(fromJson(response.data as Map<String, dynamic>));

    } catch (e) {
      if (e is DioException && e.response?.data != null) {
        // Ensure the API errors are surfaced to the caller
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      } else {
        // Only rethrow if the error is not a known ApiErr
        rethrow;
      }
    }
  }

  // Generic update method
  Future<ApiRes<void, ApiErr>> update(String path, int id, Map<String, dynamic> data) async {
    try {
      await _dio.put('$path/$id', data: data);
      return ApiRes.success(null);

    } catch (e) {
      if (e is DioException && e.response?.data != null) {
        // Ensure the API errors are surfaced to the caller
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      } else {
        // Only rethrow if the error is not a known ApiErr
        rethrow;
      }
    }
  }

  // Delete a generic resource
  Future<ApiRes<void, ApiErr>> delete(String path, int id) async {
    try {
      await _dio.delete('$path/$id');
      return ApiRes.success(null);

    } catch (e) {
      if (e is DioException && e.response?.data != null) {
        return ApiRes.error(ApiErr.fromJson(e.response!.data as Map<String, dynamic>));
      } else {
        rethrow;
      }
    }
  }

  // **********************************************************************************************
  // Actions
  // **********************************************************************************************

  // Get all actions
  Future<ApiRes<List<ApiAction>, ApiErr>> getActions() async {
    return getAll<ApiAction>('/api/actions', ApiAction.fromJson);
  }

  // Get all approved actions
  Future<ApiRes<List<ApiAction>, ApiErr>> getApprovedActions() async {
    return getAll<ApiAction>('/api/actions?approved=true', ApiAction.fromJson);
  }

  // Create an action
  Future<ApiRes<ApiAction, ApiErr>> createAction({
    required String desc,
    required int value,
    required bool approved,
    required int categoryId,
  }) async {
    return create<ApiAction>('/api/actions', {
      'desc': desc,
      'value': value,
      'approved': approved,
      'category_id': categoryId,
    }, ApiAction.fromJson);
  }

  // Get an action by id
  Future<ApiRes<ApiAction, ApiErr>> getAction(int id) async {
    return getOne<ApiAction>('/api/actions/$id', ApiAction.fromJson);
  }

  // Update an action
  Future<ApiRes<void, ApiErr>> updateAction(int id, {
    required String desc,
    required int value,
    required bool approved,
    required int categoryId,
  }) async {
    return update('/api/actions', id, {
      'desc': desc,
      'value': value,
      'approved': approved,
      'category_id': categoryId,
    });
  }

  // Delete an action
  Future<ApiRes<void, ApiErr>> deleteAction(int id) async {
    return delete('/api/actions', id);
  }

  // **********************************************************************************************
  // Categories
  // **********************************************************************************************

  // Get all categories
  Future<ApiRes<List<Category>, ApiErr>> getCategories() async {
    return getAll<Category>('/api/categories', Category.fromJson);
  }

  // Create a category
  Future<ApiRes<Category, ApiErr>> createCategory(String name) async {
    return create<Category>('/api/categories', {
      'name': name,
    }, Category.fromJson);
  }

  // Get a category by id
  Future<ApiRes<Category, ApiErr>> getCategory(int id) async {
    return getOne<Category>('/api/categories/$id', Category.fromJson);
  }

  // Update a category
  Future<ApiRes<void, ApiErr>> updateCategory(int id, String name) async {
    return update('/api/categories', id, {'name': name});
  }

  // Delete a category
  Future<ApiRes<void, ApiErr>> deleteCategory(int id) async {
    return delete('/api/categories', id);
  }

  // **********************************************************************************************
  // Points
  // **********************************************************************************************

  /// Get sum of points for a user and/or action and/or date range
  /// 
  /// - Supports ISO 8601 date time range:
  ///   - Start defines the oldest date to include in the sum
  ///   - End defines the newest date to include in the sum
  /// 
  /// #### Parameters
  /// - userId: the user id
  /// - actionId: the action id
  /// - dateRange: the date range
  /// - returns the sum of points for the user and/or action and/or date range
  Future<ApiRes<int, ApiErr>> getPointsSum(int? userId, int? actionId,
    (DateTime, DateTime)? dateRange,
  ) async {
    var params = [];
    if (userId != null) params.add('user_id=$userId');
    if (actionId != null) params.add('action_id=$actionId');
    if (dateRange != null) {
      params.add('start_date=${dateRange.$1.toUtc().toIso8601String()}');
      params.add('end_date=${dateRange.$2.toUtc().toIso8601String()}');
    }
    var path = '/api/points/sum?' + params.join('&');
    return getOne<int>(path, (json) => json['sum'] as int);
  }

  // Get all points for a user and/or action and/or date range
  Future<ApiRes<List<Points>, ApiErr>> getPoints(int? userId, int? actionId,
    (DateTime, DateTime)? dateRange,
  ) async {
    var params = [];
    if (userId != null) params.add('user_id=$userId');
    if (actionId != null) params.add('action_id=$actionId');
    if (dateRange != null) {
      params.add('start_date=${dateRange.$1.toUtc().toIso8601String()}');
      params.add('end_date=${dateRange.$2.toUtc().toIso8601String()}');
    }
    var path = '/api/points?' + params.join('&');
    return getAll<Points>(path, Points.fromJson);
  }

  // Create points
  Future<ApiRes<Points, ApiErr>> createPoints({
    required int value,
    required int userId,
    required int actionId,
  }) async {
    return create<Points>('/api/points', {
      'value': value,
      'user_id': userId,
      'action_id': actionId,
    }, Points.fromJson);
  }

  // Get points by id
  Future<ApiRes<Points, ApiErr>> getPointsById(int id) async {
    return getOne<Points>('/api/points/$id', Points.fromJson);
  }

  // Update points
  Future<ApiRes<void, ApiErr>> updatePoints(Points points) async {
    return update('/api/points', points.id, {
      'value': points.value,
      'action_id': points.actionId,
    });
  }

  // Delete points
  Future<ApiRes<void, ApiErr>> deletePoints(int id) async {
    return delete('/api/points', id);
  }

  // **********************************************************************************************
  // Rewards
  // **********************************************************************************************

  // Get all rewards
  Future<ApiRes<List<Reward>, ApiErr>> getRewards(int userId) async {
    return getAll<Reward>('/api/rewards?user_id=$userId', Reward.fromJson);
  }

  /// Get sum of rewards for a user and/or action and/or date range
  /// 
  /// - Supports ISO 8601 date time range:
  ///   - Start defines the oldest date to include in the sum
  ///   - End defines the newest date to include in the sum
  /// 
  /// #### Parameters
  /// - userId: the user id
  /// - actionId: the action id
  /// - dateRange: the date range
  /// - returns the sum of rewards for the user and/or action and/or date range
  Future<ApiRes<int, ApiErr>> getRewardSum(int? userId,
    (DateTime, DateTime)? dateRange,
  ) async {
    var params = [];
    if (userId != null) params.add('user_id=$userId');
    if (dateRange != null) {
      params.add('start_date=${dateRange.$1.toUtc().toIso8601String()}');
      params.add('end_date=${dateRange.$2.toUtc().toIso8601String()}');
    }
    var path = '/api/rewards/sum?' + params.join('&');
    return getOne<int>(path, (json) => json['sum'] as int);
  }

  // Create a reward
  Future<ApiRes<Reward, ApiErr>> createReward({
    required int value,
    required int userId,
  }) async {
    return create<Reward>('/api/rewards', {
      'value': value,
      'user_id': userId,
    }, Reward.fromJson);
  }

  // Get a reward by id
  Future<ApiRes<Reward, ApiErr>> getReward(int id) async {
    return getOne<Reward>('/api/rewards/$id', Reward.fromJson);
  }

  // Update a reward
  Future<ApiRes<void, ApiErr>> updateReward(Reward reward) async {
    return update('/api/rewards', reward.id, {
      'value': reward.value,
    });
  }

  // Delete a reward
  Future<ApiRes<void, ApiErr>> deleteReward(int id) async {
    return delete('/api/rewards', id);
  }

  // **********************************************************************************************
  // Roles
  // **********************************************************************************************

  // Get all roles
  Future<ApiRes<List<Role>, ApiErr>> getRoles() async {
    return getAll<Role>('/api/roles', Role.fromJson);
  }

  // Create a role
  Future<ApiRes<Role, ApiErr>> createRole({
    required String name,
  }) async {
    return create<Role>('/api/roles', {
      'name': name,
    }, Role.fromJson);
  }

  // Get a role by id
  Future<ApiRes<Role, ApiErr>> getRole(int id) async {
    return getOne<Role>('/api/roles/$id', Role.fromJson);
  }

  // Update a role
  Future<ApiRes<void, ApiErr>> updateRole(Role role) async {
    return update('/api/roles', role.id, {
      'name': role.name,
    });
  }

  // Delete a role
  Future<ApiRes<void, ApiErr>> deleteRole(int id) async {
    return delete('/api/roles', id);
  }

  // **********************************************************************************************
  // Users
  // **********************************************************************************************

  // Get all users
  Future<ApiRes<List<User>, ApiErr>> getUsers() async {
    return getAll<User>('/api/users', User.fromJson);
  }


  // Get all users without the given role
  Future<ApiRes<List<User>, ApiErr>> getUsersWithoutRole(int roleId) async {
    return getAll<User>('/api/users?role_id_ne=$roleId', User.fromJson);
  }

  // Create a user
  Future<ApiRes<User, ApiErr>> createUser({
    required String username,
    required String email,
  }) async {
    return create<User>('/api/users', {
      'username': username,
      'email': email,
    }, User.fromJson);
  }

  // Get a user by id
  Future<ApiRes<User, ApiErr>> getUser(int id) async {
    return getOne<User>('/api/users/$id', User.fromJson);
  }

  // Get roles for a user
  Future<ApiRes<List<Role>, ApiErr>> getUserRoles(int id) async {
    return getAll<Role>('/api/users/$id/roles', Role.fromJson);
  }

  // Update a user
  Future<ApiRes<void, ApiErr>> updateUser(User user) async {
    return update('/api/users', user.id, {
      'username': user.username,
      'email': user.email,
    });
  }

  // Delete a user
  Future<ApiRes<void, ApiErr>> deleteUser(int id) async {
    return delete('/api/users', id);
  }
} 