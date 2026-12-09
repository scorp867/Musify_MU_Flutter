import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:musify_mu/features/legal/presentation/screens/privacy_policy_screen.dart';
import 'package:musify_mu/features/legal/presentation/screens/terms_conditions_screen.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

class AboutSettingsScreen extends StatelessWidget {
  const AboutSettingsScreen({super.key});

  static const String appVersionLabel = '1.0.0+1';

  Future<void> _copyVersion(BuildContext context) async {
    await Clipboard.setData(const ClipboardData(text: appVersionLabel));
    if (!context.mounted) return;
    showSettingsSnackBar(context, message: 'Version copied to clipboard');
  }

  void _openDocument(BuildContext context, Widget screen) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => screen),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: 'About and legal',
        backButtonKey: const ValueKey<String>('about_settings_back_button'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          SettingsMetrics.screenHorizontalPadding,
          12.0,
          SettingsMetrics.screenHorizontalPadding,
          32.0,
        ),
        children: [
          const SettingsSectionHeader(title: 'Application'),
          SettingsGroup(
            children: [
              SettingsActionRow(
                key: const ValueKey<String>('settings_version_row'),
                title: 'Version',
                subtitle: appVersionLabel,
                onTap: () => _copyVersion(context),
              ),
            ],
          ),
          const SizedBox(height: SettingsMetrics.sectionGap),
          const SettingsSectionHeader(title: 'Legal'),
          SettingsGroup(
            children: [
              SettingsNavRow(
                key: const ValueKey<String>('settings_privacy_policy_row'),
                title: 'Privacy Policy',
                subtitle: 'How local storage and network data are handled',
                onTap: () =>
                    _openDocument(context, const PrivacyPolicyScreen()),
              ),
              SettingsNavRow(
                key: const ValueKey<String>('settings_terms_conditions_row'),
                title: 'Terms and Conditions',
                subtitle: 'Usage guidelines and account responsibilities',
                onTap: () =>
                    _openDocument(context, const TermsConditionsScreen()),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
