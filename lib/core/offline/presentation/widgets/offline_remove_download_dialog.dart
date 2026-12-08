import 'package:flutter/material.dart';

/// Confirmation dialog shown before removing an active or downloaded playlist
/// or collection from offline storage (`"Remove from downloads?"`).
class OfflineRemoveDownloadDialog extends StatelessWidget {
  static const Color _cardSurface = Color(0xFF1E1E1E);
  static const Color _cardBorder = Color(0xFF2C2C2C);
  static const Color _textPrimary = Color(0xFFFFFFFF);
  static const Color _textSecondary = Color(0xFFB3B3B3);
  static const Color _dangerRed = Color(0xFFE91429);

  const OfflineRemoveDownloadDialog({super.key});

  static Future<bool> show(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (_) => const OfflineRemoveDownloadDialog(),
    );
    return confirmed == true;
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const ValueKey<String>('offline_remove_download_dialog'),
      backgroundColor: _cardSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: _cardBorder),
      ),
      title: const Text(
        'Remove from downloads?',
        style: TextStyle(
          color: _textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: const Text(
        "You won't be able to play this offline.",
        style: TextStyle(
          color: _textSecondary,
          fontSize: 14,
          height: 1.4,
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey<String>('offline_remove_download_cancel_button'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text(
            'Cancel',
            style: TextStyle(color: _textSecondary),
          ),
        ),
        ElevatedButton(
          key: const ValueKey<String>('offline_remove_download_confirm_button'),
          onPressed: () => Navigator.of(context).pop(true),
          style: ElevatedButton.styleFrom(
            backgroundColor: _dangerRed,
            foregroundColor: _textPrimary,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
          child: const Text(
            'Remove',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    );
  }
}
