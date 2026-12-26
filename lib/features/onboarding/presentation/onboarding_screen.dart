import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/account/account_scope.dart';
import '../../../core/cloud/cloud_config.dart';
import '../../../core/settings/app_settings.dart';
import '../../../core/widgets/pageclock_brand_mark.dart';
import '../../auth/presentation/auth_dialogs.dart';

/// Provider tracking whether the user has finished or skipped the initial onboarding.
final onboardingCompletedProvider = StateNotifierProvider<OnboardingCompletedNotifier, bool>((ref) {
  final prefs = ref.watch(sharedPreferencesProvider);
  return OnboardingCompletedNotifier(prefs);
});

class OnboardingCompletedNotifier extends StateNotifier<bool> {
  final SharedPreferences _prefs;
  static const String key = 'pageclock_onboarding_completed_v1';

  OnboardingCompletedNotifier(this._prefs) : super(_prefs.getBool(key) ?? false);

  Future<void> complete() async {
    await _prefs.setBool(key, true);
    state = true;
  }
}

/// Modern, welcoming Onboarding screen that allows users to sign in or skip to guest mode.
class OnboardingScreen extends ConsumerStatefulWidget {
  const OnboardingScreen({super.key});

  @override
  ConsumerState<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends ConsumerState<OnboardingScreen> {
  Future<void> _completeOnboarding() async {
    await ref.read(onboardingCompletedProvider.notifier).complete();
  }

  Future<void> _onSignInPressed() async {
    await showSignInDialog(context);
    if (!mounted) return;
    final scope = ref.read(accountScopeProvider);
    if (scope.isUser) {
      await _completeOnboarding();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 32.0),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // App Brand Icon
                  Center(
                    child: Container(
                      width: 80,
                      height: 80,
                      decoration: BoxDecoration(
                        color: colors.surface,
                        borderRadius: BorderRadius.circular(22),
                        border: Border.all(
                          color: colors.outlineVariant,
                          width: 1.2,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: colors.shadow.withOpacity(0.14),
                            blurRadius: 20,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                      child: Center(
                        child: PageClockBrandMark(
                          size: 60,
                          inkColor: colors.onSurface,
                          accentColor: colors.primary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),

                  // Title & Tagline
                  Text(
                    'Welcome to PageClock',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                      color: colors.onSurface,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'READ · FOCUS · TRACK',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colors.primary,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.2,
                    ),
                  ),
                  const SizedBox(height: 32),

                  // Feature highlights cards
                  _buildFeatureRow(
                    context,
                    icon: Icons.timer_outlined,
                    title: 'Distraction-Free Focus',
                    description: 'Track reading sessions with modern flip clocks and customizable studio presets.',
                  ),
                  const SizedBox(height: 16),
                  _buildFeatureRow(
                    context,
                    icon: Icons.insights_outlined,
                    title: 'Insights & Reading Streaks',
                    description: 'Monitor daily goals, consistency scores, and export detailed PDF/CSV reports.',
                  ),
                  const SizedBox(height: 16),
                  _buildFeatureRow(
                    context,
                    icon: CloudConfig.isEnabled ? Icons.cloud_sync_outlined : Icons.lock_outline,
                    title: CloudConfig.isEnabled ? 'Optional Cloud Backup' : 'Private Offline Storage',
                    description: CloudConfig.isEnabled
                        ? 'Sign in to sync reading sessions across devices or continue offline privately.'
                        : 'Your reading sessions stay 100% private and stored locally on this device.',
                  ),
                  const SizedBox(height: 36),

                  // Only offer authentication when this build has a supported,
                  // fully configured cloud backend. Guest mode is always available.
                  if (CloudConfig.isEnabled) ...[
                    FilledButton(
                      onPressed: _onSignInPressed,
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.login_rounded, size: 20),
                          SizedBox(width: 10),
                          Text(
                            'Sign In / Sync Account',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ] else ...[
                    Text(
                      'Cloud sync is not configured in this build. Continue as a guest to keep your sessions on this device.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],

                  OutlinedButton(
                    onPressed: _completeOnboarding,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: colors.onSurface,
                      side: BorderSide(color: colors.outlineVariant),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    child: Text(
                      CloudConfig.isEnabled
                          ? 'Skip for now (Continue as Guest)'
                          : 'Continue as Guest',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (CloudConfig.isEnabled) ...[
                    const SizedBox(height: 20),
                    Text(
                      'Guest mode is 100% private and stays offline on this device. You can sign in anytime later from Settings.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFeatureRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String description,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: colors.primary.withOpacity(0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, color: colors.primary, size: 22),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: colors.onSurface,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  description,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
