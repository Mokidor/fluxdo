import '../utils/avatar_url.dart';
import '../utils/time_utils.dart';
import '../utils/url_helper.dart';
import 'user.dart';

/// 本地已保存的账号元数据（不含敏感凭证与会话 Cookie）。
///
/// 唯一标识规则：
/// - 已获知正整数 `userId` 时使用 `uid:<userId>`（用户名改名后仍稳定唯一）；
/// - 历史缓存尚未拿到 `userId` 时临时使用 `uname:<lowercase_username>`，
///   首次拉取到 `User` 后自动原地升级为 `uid:<userId>` 并迁移安全存储作用域。
class StoredAccount {
  const StoredAccount({
    required this.accountKey,
    this.userId,
    required this.username,
    this.name,
    this.avatarTemplate,
    this.animatedAvatar,
    this.trustLevel = 0,
    this.flairUrl,
    this.flairName,
    this.flairBgColor,
    this.flairColor,
    required this.lastActiveAt,
    this.sessionExpired = false,
    this.expiredReason,
  });

  final String accountKey;
  final int? userId;
  final String username;
  final String? name;
  final String? avatarTemplate;
  final String? animatedAvatar;
  final int trustLevel;
  final String? flairUrl;
  final String? flairName;
  final String? flairBgColor;
  final String? flairColor;
  final DateTime lastActiveAt;
  final bool sessionExpired;
  final String? expiredReason;

  static String keyForUserId(int userId) => 'uid:$userId';

  static String keyForUsername(String username) =>
      'uname:${username.trim().toLowerCase()}';

  static String resolveKey({int? userId, required String username}) {
    if (userId != null && userId > 0) {
      return keyForUserId(userId);
    }
    return keyForUsername(username);
  }

  String get displayName {
    final trimmed = name?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    return username;
  }

  String getAvatarUrl({int size = 120}) {
    if (animatedAvatar != null && animatedAvatar!.isNotEmpty) {
      return UrlHelper.resolveUrlWithCdn(animatedAvatar!);
    }
    if (avatarTemplate == null || avatarTemplate!.isEmpty) return '';
    final template = AvatarUrl.resolve(avatarTemplate!, size: size);
    return UrlHelper.resolveUrlWithCdn(template);
  }

  bool get hasProvisionalKey => accountKey.startsWith('uname:');

  bool matchesIdentity({int? userId, String? username}) {
    if (userId != null &&
        userId > 0 &&
        this.userId != null &&
        this.userId! > 0) {
      return this.userId == userId;
    }
    if (username != null && username.trim().isNotEmpty) {
      return this.username.toLowerCase() == username.trim().toLowerCase();
    }
    return false;
  }

  factory StoredAccount.fromUser(
    User user, {
    DateTime? lastActiveAt,
    bool sessionExpired = false,
    String? expiredReason,
  }) {
    final validId = user.id > 0 ? user.id : null;
    return StoredAccount(
      accountKey: resolveKey(userId: validId, username: user.username),
      userId: validId,
      username: user.username,
      name: user.name,
      avatarTemplate: user.avatarTemplate,
      animatedAvatar: user.animatedAvatar,
      trustLevel: user.trustLevel,
      flairUrl: user.flairUrl,
      flairName: user.flairName,
      flairBgColor: user.flairBgColor,
      flairColor: user.flairColor,
      lastActiveAt: lastActiveAt ?? DateTime.now(),
      sessionExpired: sessionExpired,
      expiredReason: expiredReason,
    );
  }

  StoredAccount mergeUser(
    User user, {
    DateTime? lastActiveAt,
    bool? sessionExpired,
    bool clearExpired = false,
  }) {
    final validId = user.id > 0 ? user.id : userId;
    final nextExpired = clearExpired
        ? false
        : (sessionExpired ?? this.sessionExpired);
    return StoredAccount(
      accountKey: resolveKey(userId: validId, username: user.username),
      userId: validId,
      username: user.username,
      name: user.name ?? name,
      avatarTemplate: user.avatarTemplate ?? avatarTemplate,
      animatedAvatar: user.animatedAvatar ?? animatedAvatar,
      trustLevel: user.trustLevel,
      flairUrl: user.flairUrl ?? flairUrl,
      flairName: user.flairName ?? flairName,
      flairBgColor: user.flairBgColor ?? flairBgColor,
      flairColor: user.flairColor ?? flairColor,
      lastActiveAt: lastActiveAt ?? this.lastActiveAt,
      sessionExpired: nextExpired,
      expiredReason: nextExpired ? expiredReason : null,
    );
  }

  StoredAccount copyWith({
    String? accountKey,
    int? userId,
    String? username,
    String? name,
    String? avatarTemplate,
    String? animatedAvatar,
    int? trustLevel,
    String? flairUrl,
    String? flairName,
    String? flairBgColor,
    String? flairColor,
    DateTime? lastActiveAt,
    bool? sessionExpired,
    String? expiredReason,
    bool clearExpiredReason = false,
  }) {
    return StoredAccount(
      accountKey: accountKey ?? this.accountKey,
      userId: userId ?? this.userId,
      username: username ?? this.username,
      name: name ?? this.name,
      avatarTemplate: avatarTemplate ?? this.avatarTemplate,
      animatedAvatar: animatedAvatar ?? this.animatedAvatar,
      trustLevel: trustLevel ?? this.trustLevel,
      flairUrl: flairUrl ?? this.flairUrl,
      flairName: flairName ?? this.flairName,
      flairBgColor: flairBgColor ?? this.flairBgColor,
      flairColor: flairColor ?? this.flairColor,
      lastActiveAt: lastActiveAt ?? this.lastActiveAt,
      sessionExpired: sessionExpired ?? this.sessionExpired,
      expiredReason: clearExpiredReason
          ? null
          : (expiredReason ?? this.expiredReason),
    );
  }

  Map<String, dynamic> toJson() => {
    'accountKey': accountKey,
    if (userId != null) 'userId': userId,
    'username': username,
    if (name != null) 'name': name,
    if (avatarTemplate != null) 'avatarTemplate': avatarTemplate,
    if (animatedAvatar != null) 'animatedAvatar': animatedAvatar,
    'trustLevel': trustLevel,
    if (flairUrl != null) 'flairUrl': flairUrl,
    if (flairName != null) 'flairName': flairName,
    if (flairBgColor != null) 'flairBgColor': flairBgColor,
    if (flairColor != null) 'flairColor': flairColor,
    'lastActiveAt': lastActiveAt.toUtc().toIso8601String(),
    'sessionExpired': sessionExpired,
    if (expiredReason != null) 'expiredReason': expiredReason,
  };

  factory StoredAccount.fromJson(Map<String, dynamic> json) {
    final rawUserId = json['userId'];
    final parsedId = rawUserId is int
        ? (rawUserId > 0 ? rawUserId : null)
        : (rawUserId is num && rawUserId.toInt() > 0
              ? rawUserId.toInt()
              : null);
    final username = (json['username']?.toString() ?? '').trim();
    final rawKey = (json['accountKey']?.toString() ?? '').trim();
    final resolvedKey = rawKey.isNotEmpty
        ? rawKey
        : resolveKey(userId: parsedId, username: username);
    final parsedActiveAt =
        TimeUtils.parseUtcTime(json['lastActiveAt']?.toString()) ??
        DateTime.fromMillisecondsSinceEpoch(0);
    return StoredAccount(
      accountKey: resolvedKey,
      userId: parsedId,
      username: username,
      name: json['name']?.toString(),
      avatarTemplate: json['avatarTemplate']?.toString(),
      animatedAvatar: json['animatedAvatar']?.toString(),
      trustLevel: (json['trustLevel'] as num?)?.toInt() ?? 0,
      flairUrl: json['flairUrl']?.toString(),
      flairName: json['flairName']?.toString(),
      flairBgColor: json['flairBgColor']?.toString(),
      flairColor: json['flairColor']?.toString(),
      lastActiveAt: parsedActiveAt,
      sessionExpired: json['sessionExpired'] == true,
      expiredReason: json['expiredReason']?.toString(),
    );
  }
}
