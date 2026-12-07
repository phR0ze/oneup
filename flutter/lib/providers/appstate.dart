import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:oneup/const.dart';
import 'package:oneup/model/apierr.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../model/api_action.dart';
import '../model/category.dart';
import '../model/device.dart';
import '../model/points.dart';
import '../model/reward.dart';
import '../model/role.dart';
import '../model/user.dart';
import '../ui/views/range.dart';
import '../utils/utils.dart';
import 'api.dart';

/// Whether the app can talk to its server yet
/// - unconfigured: no server address, or the server requires pairing and this device isn't paired
/// - setup: the server is new and waits for its first (admin) account, made with its setup key
enum ServerStatus { loading, unconfigured, setup, ready }

class AppState extends ChangeNotifier {
  static const _serverUrlKey = 'server_url';
  static const _deviceNameKey = 'device_name';
  static const _deviceTokenKey = 'device_token';
  static const _deviceCookieKey = 'device_cookie';
  static const _adminUsernameKey = 'admin_username';
  static const _defaultUrl = 'http://localhost:8080';

  // Apps keep their device token in the platform keystore (Android Keystore, libsecret). Browsers
  // never see theirs: the server keeps it in an HttpOnly cookie, and only a "paired" flag is saved.
  static const _secureStorage = FlutterSecureStorage();

  late Api _api;

  ServerStatus _serverStatus = ServerStatus.loading;
  ServerStatus get serverStatus => _serverStatus;

  // Name this device was paired as
  String? _deviceName;
  String? get deviceName => _deviceName;
  bool get isPaired => _api.isPaired;

  // Set when the server rejected this device's token, i.e. an admin removed it
  bool _deviceRemoved = false;
  bool get deviceRemoved => _deviceRemoved;

  // Whether a server address was saved; the web build always has its own server
  bool _hasServer = false;
  bool get hasServer => kIsWeb || _hasServer;

  // Username last used for an admin session on this device, to pre-fill the next one
  String? _adminUsername;
  String? get adminUsername => _adminUsername;

  AppState() {
    _setApi(Api(baseUrl: _defaultUrl));
    _init();
  }

  void _setApi(Api api) {
    _api = api;
    _api.onDeviceRemoved = _handleDeviceRemoved;
    _api.onDeviceTokenRotated = _saveDeviceToken;
  }

  // Load the saved server and device credential, then decide whether setup is needed
  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = kIsWeb ? null : prefs.getString(_serverUrlKey);
    _deviceName = prefs.getString(_deviceNameKey);
    _adminUsername = prefs.getString(_adminUsernameKey);
    final token = await _readToken();
    final cookie = kIsWeb && (prefs.getBool(_deviceCookieKey) ?? false);

    // The web build is served by the server itself and uses relative URLs, so needs no address
    if (!kIsWeb && (saved == null || saved.isEmpty)) {
      _serverStatus = ServerStatus.unconfigured;
      notifyListeners();
      return;
    }
    _hasServer = saved != null;
    _setApi(Api(baseUrl: saved ?? _defaultUrl, deviceToken: token, cookieAuth: cookie));
    final info = await _serverInfo(_api);
    _serverStatus = info.setupRequired ? ServerStatus.setup
      : !_api.isPaired && info.authRequired ? ServerStatus.unconfigured : ServerStatus.ready;
    notifyListeners();
  }

  // Save the device's next token; called on every exchange since tokens rotate
  Future<void> _saveDeviceToken(String token) async {
    if (!kIsWeb) await _secureStorage.write(key: _deviceTokenKey, value: token);
  }

  // Save or forget this device's pairing
  Future<void> _savePairing({String? token, bool cookie = false, String? name}) async {
    final prefs = await SharedPreferences.getInstance();
    if (!kIsWeb) {
      if (token != null) {
        await _secureStorage.write(key: _deviceTokenKey, value: token);
      } else {
        await _secureStorage.delete(key: _deviceTokenKey);
      }
    }
    if (cookie) {
      await prefs.setBool(_deviceCookieKey, true);
    } else {
      await prefs.remove(_deviceCookieKey);
    }
    if (token != null || cookie) {
      await prefs.setString(_deviceNameKey, name ?? '');
    } else {
      await prefs.remove(_deviceNameKey);
    }
  }

  Future<String?> _readToken() async {
    if (kIsWeb) return null;
    try {
      return await _secureStorage.read(key: _deviceTokenKey);
    } catch (_) {
      return null; // Unreadable keystore entry, e.g. after a restore to another device
    }
  }

  // Whether the server only serves paired devices and whether it's new; an unreachable server is
  // left to the views
  Future<({bool authRequired, bool setupRequired})> _serverInfo(Api api) async {
    try {
      return await api.serverInfo();
    } catch (_) {
      return (authRequired: false, setupRequired: false);
    }
  }

  // The server removed this device: forget its token and ask to pair again
  void _handleDeviceRemoved() {
    _deviceRemoved = true;
    _deviceName = null;
    _serverStatus = ServerStatus.unconfigured;
    _savePairing().catchError((_) {});
    notifyListeners();
  }

  /// Normalize a user-entered server address, defaulting to https:// when no scheme is given
  static String normalizeServerAddress(String address) {
    var value = address.trim();
    while (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    if (value.isNotEmpty && !value.contains('://')) {
      value = 'https://$value';
    }
    return value;
  }

  /// Check that a OneUp server answers at the given address; returns an error message or null
  Future<String?> checkServer(String address) async {
    try {
      final res = await Api(baseUrl: address).checkHealth();
      return res.isError ? (res.error?.message ?? 'Server returned an error') : null;
    } on DioException catch (e) {
      return e.response == null
        ? 'Could not reach $address'
        : 'Server responded with status ${e.response?.statusCode}';
    } catch (e) {
      return 'Not a OneUp server at $address';
    }
  }

  /// Address of the server this app talks to, as another device would reach it
  String get serverAddress {
    if (!kIsWeb) return _api.baseUrl;
    return _api.baseUrl.isEmpty ? Uri.base.origin : _api.baseUrl;
  }

  /// Check the server at the given address and report what it needs from this device: setup with
  /// its setup key when it's new, a pairing code when it requires one. Returns the normalized
  /// address, or an error message.
  Future<({String? error, String address, bool authRequired, bool setupRequired})>
    probeServer(String address) async
  {
    if (!kIsWeb) {
      address = normalizeServerAddress(address);
      if (address.isEmpty) {
        return (error: 'Server address cannot be empty', address: address, authRequired: false,
          setupRequired: false);
      }
      final error = await checkServer(address);
      if (error != null) {
        return (error: error, address: address, authRequired: false, setupRequired: false);
      }
    }
    try {
      final info = await Api(baseUrl: kIsWeb ? null : address).serverInfo();
      return (error: null, address: address, authRequired: info.authRequired,
        setupRequired: info.setupRequired);
    } catch (e) {
      return (error: 'Could not check the server: $e', address: address, authRequired: false,
        setupRequired: false);
    }
  }

  /// Whether the given address is the server this app already uses
  bool isCurrentServer(String address) => kIsWeb || (_hasServer && address == _api.baseUrl);

  /// Connect to a server and pair with a code, or without one if the server allows that;
  /// returns an error message or null on success
  Future<String?> connect(String address, String code) async {
    if (!kIsWeb) {
      address = normalizeServerAddress(address);
      if (address.isEmpty) return 'Server address cannot be empty';
      final error = await checkServer(address);
      if (error != null) return error;
    }
    final api = Api(baseUrl: kIsWeb ? null : address);
    final sameServer = kIsWeb || address == _api.baseUrl;

    // Keep the current pairing when reconnecting to the same server without a new code
    String? token = sameServer ? await _readToken() : null;
    bool cookie = sameServer && _api.isPaired && kIsWeb;
    String? name = sameServer ? _deviceName : null;
    if (code.trim().isNotEmpty) {
      final ApiRes<(String?, String), ApiErr> res;
      try {
        res = await api.pair(code.trim());
      } catch (e) {
        return 'Pairing failed: $e';
      }
      if (res.isError) return res.error?.message ?? 'Pairing failed';
      (token, name) = res.data!;
      cookie = kIsWeb;
    } else if (token == null && !cookie && (await _serverInfo(api)).authRequired) {
      return 'Enter a pairing code from Settings > Devices on an admin device';
    }

    // Save the server, then the pairing for it
    await _saveServer(address);
    await _usePairing(api, token, cookie, name);
    return null;
  }

  /// Set up a new server with the setup key from its log: create the first account, which is the
  /// admin, pair this device and open an admin session; returns an error message or null
  Future<String?> setupServer(String address, String setupKey, String username, String password) async {
    final api = Api(baseUrl: kIsWeb ? null : address);
    final ApiRes<(String?, String), ApiErr> res;
    try {
      res = await api.setup(setupKey: setupKey.trim(), username: username.trim(),
        password: password, deviceName: _defaultDeviceName);
    } catch (e) {
      return 'Setup failed: $e';
    }
    if (res.isError) return res.error?.message ?? 'Setup failed';
    final (token, name) = res.data!;
    await _saveServer(address);
    await _usePairing(api, token, kIsWeb, name);

    // The account was just created, so a failed login here only means no admin session yet
    try {
      if (!(await _api.login(handle: username.trim(), password: password)).isError) {
        await _saveAdminUsername(username.trim());
      }
    } catch (_) {}
    notifyListeners();
    return null;
  }

  // Name this device gets when it sets up a new server; admins can rename it under Devices
  static String get _defaultDeviceName {
    if (kIsWeb) return 'Browser';
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'Android',
      TargetPlatform.iOS => 'iOS',
      TargetPlatform.linux => 'Linux',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.windows => 'Windows',
      TargetPlatform.fuchsia => 'Fuchsia',
    };
  }

  // Remember the server address; the web build always uses the server it was served by
  Future<void> _saveServer(String address) async {
    if (kIsWeb) return;
    _hasServer = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_serverUrlKey, address);
  }

  // Save the pairing and switch to the given API client with it
  Future<void> _usePairing(Api api, String? token, bool cookie, String? name) async {
    await _savePairing(token: token, cookie: cookie, name: name);
    api
      ..deviceToken = token
      ..cookieAuth = cookie;
    _setApi(api);
    _deviceName = token != null || cookie ? name : null;
    _deviceRemoved = false;
    _serverStatus = ServerStatus.ready;
    notifyListeners();
  }

  Future<void> _saveAdminUsername(String username) async {
    _adminUsername = username;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_adminUsernameKey, username);
  }

  Widget currentView = const RangeView(range: Range.today);

  // Avatar selection (index into Const.avatarOptions)
  int _avatarIndex = 0;
  int get avatarIndex => _avatarIndex;
  void setAvatarIndex(int index) {
    _avatarIndex = index;
    notifyListeners();
  }

  AvatarOption get avatar => Const.avatarOptions[_avatarIndex];

  // Set the current view
  void setCurrentView(Widget view) {
    this.currentView = view;
    notifyListeners();
  }

  // **********************************************************************************************
  // Admin methods
  // TODO: fix this
  // * Assuming any logged in user is an admin
  // * Assuming there is only one admin user
  // **********************************************************************************************

  // Get the API address
  String get apiAddress => _api.baseUrl;

  // Check if the user is authorized
  bool isAdminAuthorized() {
    return _api.isAdminAuthorized();
  }

  // Deauthorize the user
  void deauthorize() {
    _api.deauthorize();
    notifyListeners();
  }

  // Add the new category or show a snackbar if it already exists
  // TODO: fix this
  // * Assuming any logged in user is an admin
  // * Assuming there is only one admin user
  // **********************************************************************************************
  Future<void> updateAdminPassword(BuildContext context, String password, Function()? onSuccess) async {
    final userId = _api.adminUserId;
    if (userId == null) {
      utils.showSnackBarFailure(context, 'Authorize first to change the admin password');
      return;
    }
    if (utils.notEmpty(context, password)) {
      await _mutate<void>(context,
        () => _api.createPassword(userId, password),
        onSuccess,
        'Password updated successfully!',
        'Password update failed',
      );
    }
  }

  // Login to the API
  Future<void> login(BuildContext context, String handle, String password) async {
    try {
      final res = await _api.login(handle: handle, password: password);
      if (!res.isError) {
        await _saveAdminUsername(handle);
        notifyListeners();
        Navigator.pop(context);
        utils.showSnackBarSuccess(context, 'Login successful!');
      } else {
        utils.showSnackBarFailure(context, 'Login failed: ${res.error?.message}');
      }
    } catch (error) {
      utils.showSnackBarFailure(context, 'Login failed: $error');
    }
  }

  // **********************************************************************************************
  // Generic API response handling
  // **********************************************************************************************

  // Generic function to get a single resource from the API
  Future<T> _getOne<T>(BuildContext context,
    Future<ApiRes<T, ApiErr>> Function() apiCall, String resourceName) async
  {
    try {
      final res = await apiCall();
      if (!res.isError) {
        return res.data!;
      } else {
        utils.showSnackBarFailure(context, '$resourceName retrieval failed: ${res.error?.message}');
        return 0 as T;
      }
    } catch (error) {
      utils.showSnackBarFailure(context, '$resourceName retrieval failed: $error');
      return 0 as T;
    }
  }

  // Generic function to get resources from the API
  Future<List<T>> _getAll<T>(BuildContext context,
    Future<ApiRes<List<T>, ApiErr>> Function() apiCall, String resourceName) async
  {
    try {
      final res = await apiCall();
      if (!res.isError) {
        return res.data!;
      } else {
        utils.showSnackBarFailure(context, '$resourceName retrieval failed: ${res.error?.message}');
        return [];
      }
    } catch (error) {
      utils.showSnackBarFailure(context, '$resourceName retrieval failed: $error');
      return [];
    }
  }

  // Create a new resource using the API
  Future<T?> _create<T>(BuildContext context, Future<ApiRes<T, ApiErr>> Function() apiCall,
    Function()? onSuccess, String successMessage, String errorPrefix,
  ) async {
    try {
      final res = await apiCall();
      if (!res.isError) {
        notifyListeners();
        onSuccess?.call();
        utils.showSnackBarSuccess(context, successMessage);
        return res.data!;
      } else {
        utils.showSnackBarFailure(context, '$errorPrefix: ${res.error?.message}');
        return null;
      }
    } catch (error) {
      utils.showSnackBarFailure(context, '$errorPrefix: $error');
      return null;
    }
  }

  // Handle API responses without any return value
  Future<void> _mutate<T>(BuildContext context, Future<ApiRes<T, ApiErr>> Function() apiCall,
    Function()? onSuccess, String successMessage, String errorPrefix,
  ) async {
    try {
      final res = await apiCall();
      if (!res.isError) {
        notifyListeners();
        onSuccess?.call();
        utils.showSnackBarSuccess(context, successMessage);
      } else {
        utils.showSnackBarFailure(context, '$errorPrefix: ${res.error?.message}');
      }
    } catch (error) {
      utils.showSnackBarFailure(context, '$errorPrefix: $error');
    }
  }

  // **********************************************************************************************
  // Device methods
  // **********************************************************************************************

  // Get the paired devices from the API
  Future<List<Device>> getDevices(BuildContext context) async {
    return _getAll<Device>(context, _api.getDevices, 'Device');
  }

  // Create a pairing code for a new device; returns null and shows a snackbar on failure
  Future<PairingCode?> createPairingCode(BuildContext context, String name) async {
    if (!utils.notEmpty(context, name)) return null;
    try {
      final res = await _api.createPairingCode(name);
      if (!res.isError) {
        notifyListeners();
        return res.data!;
      }
      utils.showSnackBarFailure(context, 'Pairing code creation failed: ${res.error?.message}');
    } catch (error) {
      utils.showSnackBarFailure(context, 'Pairing code creation failed: $error');
    }
    return null;
  }

  // Rename a device
  Future<void> renameDevice(BuildContext context, int id, String name) async {
    if (utils.notEmpty(context, name)) {
      await _mutate<void>(context,
        () => _api.renameDevice(id, name),
        () => Navigator.pop(context),
        'Device renamed successfully!',
        'Device rename failed',
      );
    }
  }

  // Remove a device, revoking its access
  Future<void> removeDevice(BuildContext context, int id) async {
    await _mutate<void>(context,
      () => _api.deleteDevice(id),
      null,
      'Device removed successfully!',
      'Device removal failed',
    );
  }

  // **********************************************************************************************
  // User methods
  // **********************************************************************************************

  // Get the users from the API
  Future<List<User>> getUsers(BuildContext context) async {
    return _getAll<User>(context, _api.getUsers, 'User');
  }

  // Get the users without the given role from the API
  // TODO: fix this in the future
  Future<List<User>> getUsersWithoutAdminRole(BuildContext context) async {
    return _getAll<User>(context, () => _api.getUsersWithoutRole(1), 'Users without role');
  }

  // Get the roles for a user from the API
  Future<List<Role>> getUserRoles(BuildContext context, int userId) async {
    return _getAll<Role>(context, () => _api.getUserRoles(userId), 'User roles');
  }

  // Add the new user or show a snackbar if it already exists
  Future<void> addUser(BuildContext context, String username, String email) async {
    await _mutate<User>(context,
      () => _api.createUser(username: username, email: email),
      () => Navigator.pop(context),
      'User "$username" created successfully!',
      'User "$username" creation failed',
    );
  }

  // Update the user or show a snackbar if it already exists
  Future<void> updateUser(BuildContext context, User user) async {
    await _mutate<void>(context,
      () => _api.updateUser(user),
      () => Navigator.pop(context),
      'User "${user.username}" updated successfully!',
      'User "${user.username}" update failed',
    );
  }

  // Remove the user or show a snackbar if it fails
  Future<void> removeUser(BuildContext context, int id) async {
    await _mutate<void>(context,
      () => _api.deleteUser(id),
      null,
      'User deleted successfully!',
      'User deletion failed',
    );
  }

  // **********************************************************************************************
  // Category methods
  // **********************************************************************************************

  // Get the categories from the API
  Future<List<Category>> getCategories(BuildContext context) async {
    return _getAll<Category>(context, _api.getCategories, 'Category');
  }

  // Add the new category or show a snackbar if it already exists
  Future<void> addCategory(BuildContext context, String name) async {
    await _mutate<Category>(context, 
      () => _api.createCategory(name),
      () => Navigator.pop(context),
      'Category "$name" created successfully!',
      'Category "$name" creation failed',
    );
  }

  // Update the category or show a snackbar if it already exists
  Future<void> updateCategory(BuildContext context, int id, String name) async {
    await _mutate<void>(context,
      () => _api.updateCategory(id, name),
      () => Navigator.pop(context),
      'Category "$name" updated successfully!',
      'Category "$name" update failed',
    );
  }

  // Remove the category or show a snackbar if it fails
  Future<void> removeCategory(BuildContext context, int id) async {
    await _mutate<void>(context,
      () => _api.deleteCategory(id),
      null,
      'Category deleted successfully!',
      'Category deletion failed',
    );
  }

  // **********************************************************************************************
  // Action methods
  // **********************************************************************************************

  // Get the actions from the API
  Future<List<ApiAction>> getActions(BuildContext context) async {
    return _getAll<ApiAction>(context, _api.getActions, 'Action');
  }

  // Get the approved actions from the API
  Future<List<ApiAction>> getApprovedActions(BuildContext context) async {
    return _getAll<ApiAction>(context, _api.getApprovedActions, 'Action');
  }

  // Add the new action or show a snackbar if it already exists
  Future<ApiAction?> addAction(BuildContext context, String desc, int value, bool approved, int categoryId) async {
    return await _create<ApiAction>(context,
      () => _api.createAction(desc: desc, value: value, approved: approved, categoryId: categoryId),
      () => Navigator.pop(context),
      'Action "$desc" created successfully!',
      'Action "$desc" creation failed',
    );
  }

  // Update the action or show a snackbar if it already exists
  Future<void> updateAction(BuildContext context, int id, String desc, int value, bool approved, int categoryId) async {
    await _mutate<void>(context,
      () => _api.updateAction(id, desc: desc, value: value, approved: approved, categoryId: categoryId),
      () => Navigator.pop(context),
      'Action "$desc" updated successfully!',
      'Action "$desc" update failed',
    );
  }

  // Remove the action or show a snackbar if it fails
  Future<void> removeAction(BuildContext context, int id) async {
    await _mutate<void>(context,
      () => _api.deleteAction(id),
      null,
      'Action deleted successfully!',
      'Action deletion failed',
    );
  }

  // **********************************************************************************************
  // Points methods
  // **********************************************************************************************

  // Get the sum of all points for a user and/or action within a date range
  Future<int> getPointsSum(BuildContext context, int userId, int? actionId,
    (DateTime, DateTime)? dateRange
  ) async {
    return _getOne<int>(context, () =>
      _api.getPointsSum(userId, actionId, dateRange), 'Sum');
  }

  // Get the sum of all rewards for a user within a date range
  Future<int> getRewardSum(BuildContext context, int userId,
    (DateTime, DateTime)? dateRange
  ) async {
    return _getOne<int>(context, () =>
      _api.getRewardSum(userId, dateRange), 'Sum');
  }

  // Get points for a user and/or action within a date range
  Future<List<Points>> getPoints(BuildContext context, int userId, int? actionId,
    (DateTime, DateTime)? dateRange
  ) async {
    return _getAll<Points>(context, () =>
      _api.getPoints(userId, actionId, dateRange), 'Points');
  }

  // Add points for the given user and action
  Future<void> addPoints(BuildContext context, int userId, int actionId, int value) async {
    await _mutate<Points>(context, 
      () => _api.createPoints(value: value, userId: userId, actionId: actionId),
      null,
      'Points added successfully!',
      'Points addition failed',
    );
  }

  // Remove points for the given user by adding negative points
  Future<void> cashOut(BuildContext context, int userId, int value) async {
    await _mutate<Reward>(context,
      () => _api.createReward(value: value, userId: userId),
      () => Navigator.pop(context),
      'Points cashed out successfully!',
      'Points cash out failed',
    );
  }

  // **********************************************************************************************
  // Role methods
  // **********************************************************************************************

  // Get the roles from the API
  Future<List<Role>> getRoles(BuildContext context) async {
    return _getAll<Role>(context, _api.getRoles, 'Role');
  }

  // Add the new role or show a snackbar if it already exists
  Future<void> addRole(BuildContext context, String name) async {
    await _mutate<Role>(context,
      () => _api.createRole(name: name),
      () => Navigator.pop(context),
      'Role "$name" created successfully!',
      'Role "$name" creation failed',
    );
  }

  // Update the role or show a snackbar if it already exists
  Future<void> updateRole(BuildContext context, int id, String name) async {
    await _mutate<void>(context,
      () => _api.updateRole(Role(
        id: id,
        name: name,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      )),
      () => Navigator.pop(context),
      'Role "$name" updated successfully!',
      'Role "$name" update failed',
    );
  }

  // Remove the role or show a snackbar if it fails
  Future<void> removeRole(BuildContext context, int id) async {
    await _mutate<void>(context,
      () => _api.deleteRole(id),
      null,
      'Role deleted successfully!',
      'Role deletion failed',
    );
  }
}
