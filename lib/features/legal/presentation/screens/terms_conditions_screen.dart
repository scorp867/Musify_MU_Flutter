import 'package:flutter/material.dart';

import 'package:musify_mu/features/legal/presentation/widgets/legal_document_scaffold.dart';

class TermsConditionsScreen extends StatelessWidget {
  const TermsConditionsScreen({super.key});

  static const List<LegalSection> _sections = <LegalSection>[
    LegalSection(
      title: 'Use of the application',
      paragraphs: [
        'Musify MU is provided for personal, non-commercial audio playback and local library organization on your own devices.',
      ],
    ),
    LegalSection(
      title: 'Third-party accounts and content',
      paragraphs: [
        'Streaming features require a valid account with the connected music service and remain subject to that service\'s own terms, subscription tier limits, and regional availability.',
        'Higher bitrate streams such as Very high (320 kbps) require an eligible Premium subscription.',
      ],
    ),
    LegalSection(
      title: 'Offline storage and local files',
      paragraphs: [
        'You are responsible for ensuring you have the necessary rights to play any local audio files stored on your device. Cached or downloaded media is managed locally and may be cleared anytime from Storage and cache settings.',
      ],
    ),
    LegalSection(
      title: 'Warranty disclaimer',
      paragraphs: [
        'The software is provided as-is without warranties of uninterrupted availability or third-party service compatibility.',
      ],
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return const LegalDocumentScaffold(
      title: 'Terms and Conditions',
      backButtonKey: ValueKey<String>('terms_conditions_back_button'),
      sections: _sections,
    );
  }
}
