import 'package:flutter/material.dart';

import 'package:musify_mu/features/legal/presentation/widgets/legal_document_scaffold.dart';

class PrivacyPolicyScreen extends StatelessWidget {
  const PrivacyPolicyScreen({super.key});

  static const List<LegalSection> _sections = <LegalSection>[
    LegalSection(
      title: 'Overview',
      paragraphs: [
        'Musify MU is designed as a local-first music player with optional Spotify integration. We do not sell personal data or run third-party behavioral ad trackers inside the application.',
      ],
    ),
    LegalSection(
      title: 'Data stored on your device',
      paragraphs: [
        'Authentication tokens and session cookies are stored locally in platform-encrypted storage so you stay signed in across sessions.',
        'Audio quality, playback, and cache preferences are saved locally in device preferences. Local music metadata and downloaded tracks remain on your device storage.',
      ],
    ),
    LegalSection(
      title: 'Network connections',
      paragraphs: [
        'When Online Mode is active, the app communicates directly with Spotify endpoints to retrieve catalog metadata, account profile details, and audio streams.',
        'When Offline Mode is active, network streaming requests are disabled and playback uses only local files or previously downloaded audio.',
      ],
    ),
    LegalSection(
      title: 'Your controls',
      paragraphs: [
        'You can clear temporary cached audio, remove all downloaded media, or log out and remove saved accounts from your device at any time inside Settings.',
      ],
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return const LegalDocumentScaffold(
      title: 'Privacy Policy',
      backButtonKey: ValueKey<String>('privacy_policy_back_button'),
      sections: _sections,
    );
  }
}
