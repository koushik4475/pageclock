import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState, AuthUser;
import '../../../core/account/account_scope.dart';
import '../../../core/account/user_storage_cleanup_stub.dart'
    if (dart.library.io) '../../../core/account/user_storage_cleanup_native.dart'
    as storage_cleanup;
import '../../../core/cloud/auth_callback.dart';
import '../../../core/cloud/cloud_config.dart';
import '../../../core/engine/stopwatch_engine.dart';
import '../../../core/repository/session_repository.dart';
import '../../../core/services/push_token_service.dart';
import '../../../core/settings/app_settings.dart';
import '../../friends/friend_unread_provider.dart';
import '../data/auth_repository.dart';
import '../domain/auth_models.dart';

/// Provider for the [AuthRepository]. Returns null if cloud auth is disabled.
final authRepositoryProvider = Provider<AuthRepository?>((ref) {
  if (!CloudConfig.isEnabled) {
    return null;
  }
  try {
    // Lazy access to Supabase client
    final client = Supabase.instance.client;
    return SupabaseAuthRepository(client);
  } catch (_) {
    return null;
  }
});

final userStorageCleanupProvider = Provider<Future<void> Function(String)>((ref) {
  return storage_cleanup.deleteUserStorage;
});

/// Riverpod controller managing authentication operations, OTP flows, and scope transitions.
class AuthController extends StateNotifier<AuthState> {
  final Ref _ref;
  final AuthRepository? _authRepository;
  final SharedPreferences _prefs;
  final Future<void> Function(String) _deleteUserStorage;
  StreamSubscription<AuthUser?>? _authSubscription;

  static const String otpCooldownKey = 'pageclock_otp_cooldown_deadline_ms';
  static const String timerBlockedMessage =
      'Stop or discard your running timer first.';

  AuthController({
    required Ref ref,
    required AuthRepository? authRepository,
    required SharedPreferences prefs,
    required Future<void> Function(String) deleteUserStorage,
  })  : _ref = ref,
        _authRepository = authRepository,
        _prefs = prefs,
        _deleteUserStorage = deleteUserStorage,
        super(const AuthState.unauthenticated()) {
    _init();
  }

  void _init() {
    final currentUser = _authRepository?.currentUser;
    final savedDeadline = _prefs.getInt(otpCooldownKey);
    final now = DateTime.now().millisecondsSinceEpoch;

    if (currentUser != null) {
      final scope = _ref.read(accountScopeProvider);
      if (scope.userId == currentUser.id) {
        state = AuthState.authenticated(currentUser);
      } else {
        state = const AuthState.loading();
        unawaited(_restoreAuthenticatedUser(currentUser));
      }
    } else if (savedDeadline != null && savedDeadline > now) {
      state = AuthState.otpSent(
        email: '',
        cooldownDeadlineMs: savedDeadline,
      );
    }

    _authSubscription = _authRepository?.authStateChanges().listen((AuthUser? user) async {
      if (user != null) {
        if (!await _activateUserScope(user.id)) {
          if (!mounted) return;
          state = const AuthState.error(timerBlockedMessage);
          await _authRepository.signOut();
          return;
        }
        if (!mounted) return;
        state = AuthState.authenticated(user);
      } else {
        if (!mounted) return;
        // A null auth event can also occur during offline token refresh or
        // session restoration. Only explicit signOut/deleteAccount actions
        // switch the persisted local account partition back to Guest.
        state = const AuthState.unauthenticated();
      }
    });
  }

  Future<void> _restoreAuthenticatedUser(AuthUser user) async {
    if (await _activateUserScope(user.id)) {
      if (!mounted) return;
      state = AuthState.authenticated(user);
      return;
    }
    if (!mounted) return;
    state = const AuthState.error(timerBlockedMessage);
    await _authRepository?.signOut();
  }

  /// Switches to an isolated account partition. On native platforms, preserve
  /// completed guest sessions in the existing import queue before opening the
  /// account-specific Drift database. Running timers are never migrated.
  Future<bool> _activateUserScope(String userId) async {
    final currentScope = _ref.read(accountScopeProvider);
    if (currentScope.isUser && currentScope.userId == userId) return true;
    if (isTimerActive()) return false;
    if (currentScope.isGuest && !kIsWeb) {
      final localRepository = _ref.read(sessionRepositoryProvider);
      final sessions = await localRepository.getAllSessions();
      final completed = sessions
          .where((session) => session.endedAtUtc != null)
          .map((session) => session.toMap())
          .toList();
      if (completed.isNotEmpty) {
        await _prefs.setString(
          AccountScope.guestSessionsKey,
          jsonEncode(completed),
        );
      } else {
        await _prefs.remove(AccountScope.guestSessionsKey);
      }
    }
    if (isTimerActive()) return false;
    await _ref.read(accountScopeProvider.notifier).setUser(userId);
    return true;
  }

  /// Evaluates whether the stopwatch is currently active (running or paused).
  ///
  /// Invariant (§7.3): Scope must never change while a timer is active.
  bool isTimerActive() {
    final status = _ref.read(stopwatchProvider).status;
    return status != StopwatchStatus.idle;
  }

  /// Sends a 6-digit OTP code to [email].
  Future<bool> sendOtp(String email) async {
    if (isTimerActive()) {
      state = const AuthState.error(timerBlockedMessage);
      return false;
    }

    final trimmedEmail = email.trim();
    if (trimmedEmail.isEmpty || !trimmedEmail.contains('@')) {
      state = const AuthState.error('Please enter a valid email address.');
      return false;
    }

    if (_authRepository == null) {
      state = const AuthState.error('Cloud authentication is not enabled.');
      return false;
    }

    state = AuthState.loading(pendingEmail: trimmedEmail);
    try {
      await _authRepository.signInWithOtp(trimmedEmail);

      final deadline = DateTime.now().millisecondsSinceEpoch + 60000;
      await _prefs.setInt(otpCooldownKey, deadline);

      state = AuthState.otpSent(
        email: trimmedEmail,
        cooldownDeadlineMs: deadline,
      );
      return true;
    } catch (e) {
      final msg = _mapAuthError(e);
      state = AuthState.error(msg, pendingEmail: trimmedEmail);
      return false;
    }
  }

  /// Verifies a 6-digit OTP code.
  Future<bool> verifyOtp(String token) async {
    if (isTimerActive()) {
      state = const AuthState.error(timerBlockedMessage);
      return false;
    }

    final email = state.emailPendingOtp;
    if (email == null || email.isEmpty) {
      state = const AuthState.error('No pending email verification.');
      return false;
    }

    if (_authRepository == null) {
      state = const AuthState.error('Cloud authentication is not enabled.');
      return false;
    }

    state = AuthState.loading(pendingEmail: email);
    try {
      final user = await _authRepository.verifyOtp(
        email: email,
        token: token.trim(),
      );

      if (user != null) {
        await _prefs.remove(otpCooldownKey);
        if (!await _activateUserScope(user.id)) {
          await _authRepository.signOut();
          state = const AuthState.error(timerBlockedMessage);
          return false;
        }
        AuthCallbackSanitizer.cleanQueryParams();
        state = AuthState.authenticated(user);
        return true;
      } else {
        state = const AuthState.error('Invalid verification code.');
        return false;
      }
    } catch (e) {
      final msg = _mapAuthError(e);
      state = AuthState.error(msg, pendingEmail: email);
      return false;
    }
  }

  /// Initiates Google OAuth redirect flow with PKCE.
  Future<bool> signInWithGoogle() async {
    if (isTimerActive()) {
      state = const AuthState.error(timerBlockedMessage);
      return false;
    }

    if (_authRepository == null) {
      state = const AuthState.error('Cloud authentication is not enabled.');
      return false;
    }

    state = const AuthState.loading();
    try {
      await _authRepository.signInWithGoogle();
      return true;
    } catch (e) {
      final msg = _mapAuthError(e);
      state = AuthState.error(msg);
      return false;
    }
  }

  /// Signs out of current account and switches to guest scope.
  Future<bool> signOut() async {
    if (isTimerActive()) {
      state = const AuthState.error(timerBlockedMessage);
      return false;
    }

    state = const AuthState.loading();
    try {
      try {
        await PushTokenService.unregisterCurrentToken();
      } catch (_) {}
      await _authRepository?.signOut();
      try {
        _ref.read(friendUnreadProvider.notifier).reset();
      } catch (_) {}
      await _ref.read(accountScopeProvider.notifier).setGuest();
      state = const AuthState.unauthenticated();
      return true;
    } catch (e) {
      final msg = _mapAuthError(e);
      state = AuthState.error(msg);
      return false;
    }
  }

  /// Deletes the authenticated account and purges local user partition data.
  Future<bool> deleteAccount() async {
    if (isTimerActive()) {
      state = const AuthState.error(timerBlockedMessage);
      return false;
    }

    final currentUser = state.user ?? _authRepository?.currentUser;
    if (currentUser == null) return false;

    state = const AuthState.loading();
    try {
      try {
        await PushTokenService.unregisterCurrentToken();
      } catch (_) {}
      final deleted = await _authRepository?.deleteAccount() ?? false;
      if (deleted) {
        if (!kIsWeb) await _deleteUserStorage(currentUser.id);
        // Wipe local user partition, subjects, and sync metadata
        await _prefs.remove(AccountScope.userSessionsKey(currentUser.id));
        await _prefs.remove(AccountScope.userSubjectsKey(currentUser.id));
        await _prefs.remove(AccountScope.syncMetaKey(currentUser.id));
        try {
          _ref.read(friendUnreadProvider.notifier).reset();
        } catch (_) {}
        await _ref.read(accountScopeProvider.notifier).setGuest();
        state = const AuthState.unauthenticated();
        return true;
      } else {
        state = const AuthState.error('Could not delete account. Please try again.');
        return false;
      }
    } catch (e) {
      final msg = _mapAuthError(e);
      state = AuthState.error(msg);
      return false;
    }
  }

  /// Maps backend exception details to calm, user-safe copy.
  String _mapAuthError(dynamic e) {
    final str = e.toString().toLowerCase();
    if (str.contains('over_email_send_rate_limit') ||
        str.contains('rate limit') ||
        str.contains('too many requests')) {
      return 'Too many login attempts. Please wait a few minutes before trying again.';
    }
    if (str.contains('otp_expired') || str.contains('expired')) {
      return 'The code has expired. Please request a new code.';
    }
    if (str.contains('invalid') || str.contains('token')) {
      return 'The code entered is invalid. Please try again.';
    }
    return 'Authentication could not be completed. Please try again.';
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }
}

/// Provider for [AuthController].
final authControllerProvider =
    StateNotifierProvider<AuthController, AuthState>((ref) {
  final repo = ref.watch(authRepositoryProvider);
  final prefs = ref.watch(sharedPreferencesProvider);
  final deleteUserStorage = ref.watch(userStorageCleanupProvider);
  return AuthController(
    ref: ref,
    authRepository: repo,
    prefs: prefs,
    deleteUserStorage: deleteUserStorage,
  );
});
