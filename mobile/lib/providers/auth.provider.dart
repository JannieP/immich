import 'dart:convert';

import 'package:flutter_udid/flutter_udid.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/models/user.model.dart';
import 'package:immich_mobile/domain/services/user.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/models/auth/auth_state.model.dart';
import 'package:immich_mobile/models/auth/login_response.model.dart';
import 'package:immich_mobile/providers/account.provider.dart';
import 'package:immich_mobile/providers/api.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/user.provider.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/auth.service.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/services/secure_storage.service.dart';
import 'package:immich_mobile/services/widget.service.dart';
import 'package:immich_mobile/utils/debug_print.dart';
import 'package:logging/logging.dart';
import 'package:openapi/api.dart';

final authProvider = StateNotifierProvider<AuthNotifier, AuthState>((ref) {
  return AuthNotifier(
    ref.watch(authServiceProvider),
    ref.watch(apiServiceProvider),
    ref.watch(userServiceProvider),
    ref.watch(secureStorageServiceProvider),
    ref.watch(widgetServiceProvider),
    ref,
  );
});

/// Outcome of a successful login: the server response, plus whether the login
/// moved the app onto a different account's database.
///
/// When [switched] is true the app is rebuilding against the new account and
/// the caller must not keep using its `ref`; the splash screen resumes the
/// session for the new account.
class LoginResult {
  const LoginResult({required this.response, required this.switched, required this.authenticated});

  final LoginResponse response;
  final bool switched;

  /// Whether the session was established locally. Always true when [switched],
  /// because the splash screen establishes it after the rebuild.
  final bool authenticated;
}

class AuthNotifier extends StateNotifier<AuthState> {
  final AuthService _authService;
  final ApiService _apiService;
  final UserService _userService;

  final SecureStorageService _secureStorageService;
  final WidgetService _widgetService;
  final Ref _ref;
  final _log = Logger("AuthenticationNotifier");

  static const Duration _timeoutDuration = Duration(seconds: 7);

  AuthNotifier(
    this._authService,
    this._apiService,
    this._userService,

    this._secureStorageService,
    this._widgetService,
    this._ref,
  ) : super(
        const AuthState(
          deviceId: "",
          userId: "",
          userEmail: "",
          name: '',
          profileImagePath: '',
          isAdmin: false,
          isAuthenticated: false,
        ),
      );

  Future<String> validateServerUrl(String url) {
    return _authService.validateServerUrl(url);
  }

  /// Validating the url is the alternative connecting server url without
  /// saving the information to the local database
  Future<bool> validateAuxilaryServerUrl(String url) async {
    try {
      final validEndpoint = await _apiService.resolveEndpoint(url);
      return await _authService.validateAuxilaryServerUrl(validEndpoint);
    } catch (_) {
      return false;
    }
  }

  Future<LoginResult> login(String email, String password) async {
    final response = await _authService.login(email, password);
    return completeLogin(response);
  }

  /// Finishes a login that already produced an [LoginResponse], e.g. from the
  /// password form or the OAuth flow: records the account and, if it lives in a
  /// different database, switches to it.
  Future<LoginResult> completeLogin(LoginResponse response) async {
    final before = _ref.read(activeAccountProvider);
    await _registerAccount(response);
    final after = _ref.read(activeAccountProvider);

    // A login lands on a new database only when it is not the first account and
    // it is not the account that is already active. The first account adopts
    // the legacy database, so it never switches.
    final switched = before != null && after != null && after.databaseName != before.databaseName;
    bool authenticated;
    if (switched) {
      await _ref.read(accountSwitchProvider)(after.databaseName);
      authenticated = true;
    } else {
      authenticated = await saveAuthInfo(accessToken: response.accessToken);
    }

    return LoginResult(response: response, switched: switched, authenticated: authenticated);
  }

  /// Records the just-logged-in user in the account registry, so it can be
  /// switched back to later. The database name is assigned by the service.
  Future<void> _registerAccount(LoginResponse response) async {
    final endpoint = Store.tryGet(StoreKey.serverEndpoint);
    if (endpoint == null || endpoint.isEmpty) {
      _log.warning('Cannot register account: no server endpoint is stored');
      return;
    }

    final account = Account(
      id: Account.idFor(serverEndpoint: endpoint, userId: response.userId),
      serverUrl: Store.tryGet(StoreKey.serverUrl) ?? '',
      serverEndpoint: endpoint,
      userId: response.userId,
      email: response.userEmail,
      name: response.name,
      accessToken: response.accessToken,
      databaseName: '',
      profileImagePath: response.profileImagePath,
      isAdmin: response.isAdmin,
    );
    await _ref.read(accountRegistryProvider.notifier).addAccount(account);
  }

  Future<void> logout() async {
    final active = _ref.read(activeAccountProvider);
    try {
      await _secureStorageService.delete(kSecuredPinCode);
      await _widgetService.clearCredentials();

      await _authService.logout();
      await _ref.read(backgroundUploadServiceProvider).cancel();
      _ref.read(foregroundUploadServiceProvider).cancel();
    } finally {
      await _cleanUp();
      // Signing out only forgets the active account; any other account stays
      // signed in and becomes active, or the app falls back to the login page.
      if (active != null) {
        await _ref.read(accountRegistryProvider.notifier).removeAccount(active.id);
        await _ref.read(accountSwitchProvider)(_ref.read(activeAccountProvider)?.databaseName);
      }
    }
  }

  Future<void> _cleanUp() async {
    state = const AuthState(
      deviceId: "",
      userId: "",
      userEmail: "",
      name: '',
      profileImagePath: '',
      isAdmin: false,
      isAuthenticated: false,
    );
  }

  void updateUserProfileImagePath(String path) {
    state = state.copyWith(profileImagePath: path);
  }

  Future<bool> changePassword(String newPassword) async {
    try {
      await _authService.changePassword(newPassword);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> saveAuthInfo({required String accessToken}) async {
    await Store.put(StoreKey.accessToken, accessToken);
    await _apiService.updateHeaders();

    final serverEndpoint = Store.get(StoreKey.serverEndpoint);
    final headerMap = _ref.read(appConfigProvider).network.customHeaders;
    final customHeaders = headerMap.isEmpty ? null : jsonEncode(headerMap);
    await _widgetService.writeCredentials(serverEndpoint, accessToken, customHeaders);

    // Get the deviceid from the store if it exists, otherwise generate a new one
    final String deviceId = Store.tryGet(StoreKey.deviceId) ?? await FlutterUdid.consistentUdid;

    UserDto? user = _userService.tryGetMyUser();

    try {
      final serverUser = await _userService.refreshMyUser().timeout(_timeoutDuration);
      if (serverUser == null) {
        _log.severe("Unable to get user information from the server.");
      } else {
        // If the user information is successfully retrieved, update the store
        // Due to the flow of the code, this will always happen on first login
        user = serverUser;
        await Store.put(StoreKey.deviceId, deviceId);
      }
    } on ApiException catch (error, stackTrace) {
      if (error.code == 401) {
        _log.severe("Unauthorized access, token likely expired. Logging out.");
        return false;
      }
      _log.severe("Error getting user information from the server [API EXCEPTION]", stackTrace);
    } catch (error, stackTrace) {
      _log.severe("Error getting user information from the server [CATCH ALL]", error, stackTrace);
      dPrint(() => "Error getting user information from the server [CATCH ALL] $error $stackTrace");
    }

    // If the user is null, the login was not successful
    // and we don't have a local copy of the user from a prior successful login
    if (user == null) {
      return false;
    }

    state = state.copyWith(
      deviceId: deviceId,
      userId: user.id,
      userEmail: user.email,
      isAuthenticated: true,
      name: user.name,
      isAdmin: user.isAdmin,
    );

    return true;
  }

  Future<void> saveWifiName(String wifiName) async {
    await _ref.read(settingsProvider).write(.networkPreferredWifiName, wifiName);
  }

  Future<void> saveLocalEndpoint(String url) async {
    await _ref.read(settingsProvider).write(.networkLocalEndpoint, url);
    await _apiService.updateHeaders();
  }

  String? getSavedWifiName() {
    return _ref.read(appConfigProvider).network.preferredWifiName;
  }

  String? getSavedLocalEndpoint() {
    return _ref.read(appConfigProvider).network.localEndpoint;
  }

  /// Returns the current server endpoint (with /api) URL from the store
  String? getServerEndpoint() {
    return Store.tryGet(StoreKey.serverEndpoint);
  }

  Future<String?> setOpenApiServiceEndpoint() {
    return _authService.setOpenApiServiceEndpoint();
  }

  Future<bool> unlockPinCode(String pinCode) {
    return _authService.unlockPinCode(pinCode);
  }

  Future<void> lockPinCode() {
    return _authService.lockPinCode();
  }

  Future<void> setupPinCode(String pinCode) {
    return _authService.setupPinCode(pinCode);
  }
}
