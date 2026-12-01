import 'dart:convert';

import 'package:crypto/crypto.dart';

/// One signed-in account: a single Immich user on a single server.
///
/// The app can hold several of these at once and switch between them without
/// logging out. [id] is derived from the server endpoint and the user id, so
/// adding the same user twice is idempotent and the id is stable across logins
/// -- which matters because it also names the account's local database file.
class Account {
  const Account({
    required this.id,
    required this.serverUrl,
    required this.serverEndpoint,
    required this.userId,
    required this.email,
    required this.name,
    required this.accessToken,
    required this.databaseName,
    this.profileImagePath = '',
    this.isAdmin = false,
  });

  final String id;
  final String serverUrl;
  final String serverEndpoint;
  final String userId;
  final String email;
  final String name;
  final String accessToken;

  /// Name (without the `.sqlite` suffix) of this account's local database.
  ///
  /// Assigned when the account is added: the first account adopts the legacy
  /// `immich` database so an existing library is kept without a re-sync, and
  /// every later account gets `immich_<id>`.
  final String databaseName;
  final String profileImagePath;
  final bool isAdmin;

  /// Stable identity for an account. The same user on the same server always
  /// hashes to the same id, so re-adding a user is a no-op rather than a second
  /// entry, and the local database file name does not change between logins.
  static String idFor({required String serverEndpoint, required String userId}) {
    return sha1.convert(utf8.encode('$serverEndpoint|$userId')).toString();
  }

  /// Database name used before multi-account, adopted by the first account so
  /// an existing library is kept without a re-sync.
  static const String legacyDatabaseName = 'immich';

  /// Database name for an account that is not the first one.
  static String databaseNameFor(String id) => 'immich_$id';

  /// Builds an account from the values a single-account install already holds,
  /// so the existing login can be adopted as the first entry of the registry
  /// without a re-login.
  factory Account.fromLegacy({
    required String serverUrl,
    required String serverEndpoint,
    required String accessToken,
    required String userId,
    required String email,
    required String name,
    String profileImagePath = '',
    bool isAdmin = false,
  }) {
    return Account(
      id: Account.idFor(serverEndpoint: serverEndpoint, userId: userId),
      serverUrl: serverUrl,
      serverEndpoint: serverEndpoint,
      userId: userId,
      email: email,
      name: name,
      accessToken: accessToken,
      databaseName: legacyDatabaseName,
      profileImagePath: profileImagePath,
      isAdmin: isAdmin,
    );
  }

  Account copyWith({
    String? serverUrl,
    String? serverEndpoint,
    String? userId,
    String? email,
    String? name,
    String? accessToken,
    String? databaseName,
    String? profileImagePath,
    bool? isAdmin,
  }) {
    return Account(
      id: id,
      serverUrl: serverUrl ?? this.serverUrl,
      serverEndpoint: serverEndpoint ?? this.serverEndpoint,
      userId: userId ?? this.userId,
      email: email ?? this.email,
      name: name ?? this.name,
      accessToken: accessToken ?? this.accessToken,
      databaseName: databaseName ?? this.databaseName,
      profileImagePath: profileImagePath ?? this.profileImagePath,
      isAdmin: isAdmin ?? this.isAdmin,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'serverUrl': serverUrl,
    'serverEndpoint': serverEndpoint,
    'userId': userId,
    'email': email,
    'name': name,
    'accessToken': accessToken,
    'databaseName': databaseName,
    'profileImagePath': profileImagePath,
    'isAdmin': isAdmin,
  };

  factory Account.fromJson(Map<String, dynamic> json) {
    return Account(
      id: json['id'] as String,
      serverUrl: json['serverUrl'] as String? ?? '',
      serverEndpoint: json['serverEndpoint'] as String? ?? '',
      userId: json['userId'] as String? ?? '',
      email: json['email'] as String? ?? '',
      name: json['name'] as String? ?? '',
      accessToken: json['accessToken'] as String? ?? '',
      databaseName: json['databaseName'] as String? ?? 'immich',
      profileImagePath: json['profileImagePath'] as String? ?? '',
      isAdmin: json['isAdmin'] as bool? ?? false,
    );
  }

  @override
  String toString() => 'Account(id: $id, userId: $userId, email: $email, endpoint: $serverEndpoint)';

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is Account &&
        other.id == id &&
        other.serverUrl == serverUrl &&
        other.serverEndpoint == serverEndpoint &&
        other.userId == userId &&
        other.email == email &&
        other.name == name &&
        other.accessToken == accessToken &&
        other.databaseName == databaseName &&
        other.profileImagePath == profileImagePath &&
        other.isAdmin == isAdmin;
  }

  @override
  int get hashCode =>
      Object.hash(id, serverUrl, serverEndpoint, userId, email, name, accessToken, databaseName, profileImagePath, isAdmin);
}

/// The set of accounts the app knows about, and which one is active.
class AccountRegistry {
  const AccountRegistry({this.accounts = const [], this.activeAccountId});

  final List<Account> accounts;
  final String? activeAccountId;

  bool get isEmpty => accounts.isEmpty;

  /// The active account, or null when none is selected or the id is unknown.
  Account? get active {
    final id = activeAccountId;
    if (id == null) {
      return null;
    }
    for (final account in accounts) {
      if (account.id == id) {
        return account;
      }
    }
    return null;
  }

  AccountRegistry copyWith({List<Account>? accounts, String? activeAccountId, bool clearActive = false}) {
    return AccountRegistry(
      accounts: accounts ?? this.accounts,
      activeAccountId: clearActive ? null : activeAccountId ?? this.activeAccountId,
    );
  }

  /// The accounts in the order the background worker should run them: every
  /// account except the active one first, then the active one last.
  ///
  /// The native HTTP client keeps a single cookie jar for the whole process, so
  /// running the active account last leaves its token in that jar -- the token
  /// the foreground app expects to find there when it next makes a request.
  List<Account> inBackgroundRunOrder() {
    final active = this.active;
    return [
      for (final account in accounts)
        if (account.id != active?.id) account,
      ?active,
    ];
  }

  Map<String, dynamic> toJson() => {
    'accounts': accounts.map((account) => account.toJson()).toList(),
    'activeAccountId': activeAccountId,
  };

  factory AccountRegistry.fromJson(Map<String, dynamic> json) {
    final accounts = <Account>[];
    final rawAccounts = json['accounts'];
    if (rawAccounts is List) {
      for (final entry in rawAccounts) {
        if (entry is Map<String, dynamic>) {
          accounts.add(Account.fromJson(entry));
        } else if (entry is Map) {
          accounts.add(Account.fromJson(Map<String, dynamic>.from(entry)));
        }
      }
    }
    return AccountRegistry(
      accounts: accounts,
      activeAccountId: json['activeAccountId'] as String?,
    );
  }
}
