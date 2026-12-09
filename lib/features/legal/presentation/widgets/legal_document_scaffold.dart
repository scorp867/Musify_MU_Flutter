import 'package:flutter/material.dart';

import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';
import 'package:musify_mu/features/settings/presentation/widgets/settings_components.dart';

/// Immutable section definition for legal document screens.
@immutable
final class LegalSection {
  final String title;
  final List<String> paragraphs;

  const LegalSection({
    required this.title,
    required this.paragraphs,
  });
}

/// Shared dark Figma-styled reader layout for legal documents.
class LegalDocumentScaffold extends StatelessWidget {
  final String title;
  final Key backButtonKey;
  final List<LegalSection> sections;

  const LegalDocumentScaffold({
    super.key,
    required this.title,
    required this.backButtonKey,
    required this.sections,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsColors.scaffold,
      appBar: buildSettingsAppBar(
        context,
        title: title,
        backButtonKey: backButtonKey,
      ),
      body: ListView.separated(
        padding: const EdgeInsets.fromLTRB(
          SettingsMetrics.screenHorizontalPadding,
          12.0,
          SettingsMetrics.screenHorizontalPadding,
          32.0,
        ),
        itemCount: sections.length,
        separatorBuilder: (_, _) =>
            const SizedBox(height: SettingsMetrics.sectionGap),
        itemBuilder: (context, index) {
          final section = sections[index];
          return Column(
            key: ValueKey<String>('legal_section_${section.title}'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SettingsSectionHeader(title: section.title),
              _LegalSectionCard(paragraphs: section.paragraphs),
            ],
          );
        },
      ),
    );
  }
}

class _LegalSectionCard extends StatelessWidget {
  final List<String> paragraphs;

  const _LegalSectionCard({required this.paragraphs});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16.0),
      decoration: BoxDecoration(
        color: SettingsColors.groupSurface,
        borderRadius: SettingsMetrics.cardBorderRadius,
        border: Border.all(
          color: SettingsColors.border,
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (int i = 0; i < paragraphs.length; i++) ...[
            if (i > 0) const SizedBox(height: 12.0),
            Text(
              paragraphs[i],
              style: const TextStyle(
                color: SettingsColors.textSecondary,
                fontSize: 13.5,
                height: 1.5,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
