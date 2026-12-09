import 'package:flutter/material.dart';

import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/presentation/theme/settings_theme.dart';

/// Consistent Figma-style AppBar used across Settings Hub and sub-screens.
AppBar buildSettingsAppBar(
  BuildContext context, {
  required String title,
  Key? backButtonKey,
  List<Widget>? actions,
}) {
  return AppBar(
    backgroundColor: SettingsColors.scaffold,
    surfaceTintColor: Colors.transparent,
    elevation: 0.0,
    scrolledUnderElevation: 0.0,
    toolbarHeight: 58.0,
    centerTitle: false,
    titleSpacing: 4.0,
    leading: IconButton(
      key: backButtonKey,
      icon: const Icon(
        Icons.arrow_back_rounded,
        size: 22.0,
        color: SettingsColors.textPrimary,
      ),
      tooltip: 'Back',
      onPressed: () => Navigator.of(context).pop(),
    ),
    title: Text(
      title,
      style: const TextStyle(
        color: SettingsColors.textPrimary,
        fontSize: 18.0,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.2,
      ),
    ),
    actions: actions,
  );
}

/// Shows a consistent dark floating confirmation snackbar.
void showSettingsSnackBar(
  BuildContext context, {
  required String message,
}) {
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: const TextStyle(
            color: SettingsColors.textPrimary,
            fontSize: 13.5,
            fontWeight: FontWeight.w500,
          ),
        ),
        backgroundColor: SettingsColors.surfaceElevated,
        behavior: SnackBarBehavior.floating,
        elevation: 0.0,
        margin: const EdgeInsets.fromLTRB(16.0, 0.0, 16.0, 16.0),
        shape: RoundedRectangleBorder(
          borderRadius: SettingsMetrics.cardBorderRadius,
          side: const BorderSide(
            color: SettingsColors.border,
            width: SettingsMetrics.borderWidth,
          ),
        ),
        duration: const Duration(seconds: 2),
      ),
    );
}

/// Shows a reusable Figma-styled dark confirmation dialog with rectangular buttons.
Future<bool> showSettingsConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String cancelLabel,
  required String confirmLabel,
  required Key cancelKey,
  required Key confirmKey,
  bool isDestructive = false,
  bool confirmEnabled = true,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) {
      final confirmColor = isDestructive
          ? SettingsColors.danger
          : SettingsColors.onlineAccent;
      final confirmForeground =
          isDestructive ? SettingsColors.textPrimary : Colors.black;

      return AlertDialog(
        backgroundColor: SettingsColors.groupSurface,
        elevation: 0.0,
        shape: RoundedRectangleBorder(
          borderRadius: SettingsMetrics.cardBorderRadius,
          side: const BorderSide(
            color: SettingsColors.border,
            width: SettingsMetrics.borderWidth,
          ),
        ),
        title: Text(
          title,
          style: const TextStyle(
            color: SettingsColors.textPrimary,
            fontSize: 17.0,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.2,
          ),
        ),
        content: Text(
          message,
          style: const TextStyle(
            color: SettingsColors.textSecondary,
            fontSize: 13.5,
            height: 1.45,
          ),
        ),
        actions: [
          TextButton(
            key: cancelKey,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            style: TextButton.styleFrom(
              foregroundColor: SettingsColors.textSecondary,
              shape: RoundedRectangleBorder(
                borderRadius: SettingsMetrics.cardBorderRadius,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 10.0),
            ),
            child: Text(cancelLabel),
          ),
          ElevatedButton(
            key: confirmKey,
            onPressed:
                confirmEnabled ? () => Navigator.of(dialogContext).pop(true) : null,
            style: ElevatedButton.styleFrom(
              backgroundColor: confirmColor,
              foregroundColor: confirmForeground,
              disabledBackgroundColor: SettingsColors.surfaceElevated,
              disabledForegroundColor: SettingsColors.textMuted,
              elevation: 0.0,
              shape: RoundedRectangleBorder(
                borderRadius: SettingsMetrics.cardBorderRadius,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 10.0),
            ),
            child: Text(
              confirmLabel,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      );
    },
  );
  return result == true;
}

/// Compact rectangular indicator showing the active runtime mode (`Online` / `Offline`).
class SettingsModeBadge extends StatelessWidget {
  final bool isOnlineMode;

  const SettingsModeBadge({
    super.key,
    required this.isOnlineMode,
  });

  @override
  Widget build(BuildContext context) {
    final accent =
        isOnlineMode ? SettingsColors.onlineAccent : SettingsColors.offlineAccent;
    final label = isOnlineMode ? 'Online' : 'Offline';

    return Container(
      key: ValueKey<String>(
        isOnlineMode
            ? 'settings_mode_badge_online'
            : 'settings_mode_badge_offline',
      ),
      margin: const EdgeInsets.only(right: 16.0),
      padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 5.0),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        borderRadius: SettingsMetrics.badgeBorderRadius,
        border: Border.all(
          color: accent.withValues(alpha: 0.35),
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6.0,
            height: 6.0,
            decoration: BoxDecoration(
              color: accent,
              borderRadius: BorderRadius.circular(2.0),
            ),
          ),
          const SizedBox(width: 6.0),
          Text(
            label,
            style: TextStyle(
              color: accent,
              fontSize: 12.0,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
        ],
      ),
    );
  }
}

/// Minimal tracked uppercase section label with an optional active status dot.
class SettingsSectionHeader extends StatelessWidget {
  final String title;
  final bool isActiveMode;
  final Color? activeAccent;
  final EdgeInsetsGeometry padding;

  const SettingsSectionHeader({
    super.key,
    required this.title,
    this.isActiveMode = false,
    this.activeAccent,
    this.padding = const EdgeInsets.fromLTRB(4.0, 0.0, 4.0, 8.0),
  });

  @override
  Widget build(BuildContext context) {
    final effectiveAccent = switch (activeAccent) {
      final value? => value,
      null => SettingsColors.onlineAccent,
    };

    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: Text(
              title.toUpperCase(),
              style: const TextStyle(
                color: SettingsColors.textSecondary,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.8,
              ),
            ),
          ),
          if (isActiveMode)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6.0,
                  height: 6.0,
                  decoration: BoxDecoration(
                    color: effectiveAccent,
                    borderRadius: BorderRadius.circular(2.0),
                  ),
                ),
                const SizedBox(width: 5.0),
                Text(
                  'Active',
                  style: TextStyle(
                    color: effectiveAccent,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// Inset-grouped dark container separating child rows with crisp 1px hairlines.
class SettingsGroup extends StatelessWidget {
  final List<Widget> children;
  final double dividerInset;

  const SettingsGroup({
    super.key,
    required this.children,
    this.dividerInset = SettingsMetrics.defaultDividerInset,
  });

  @override
  Widget build(BuildContext context) {
    final items = <Widget>[];
    for (int i = 0; i < children.length; i++) {
      if (i > 0) {
        items.add(
          Container(
            height: SettingsMetrics.borderWidth,
            margin: EdgeInsets.only(left: dividerInset),
            color: SettingsColors.divider,
          ),
        );
      }
      items.add(children[i]);
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: SettingsColors.groupSurface,
        borderRadius: SettingsMetrics.cardBorderRadius,
        border: Border.all(
          color: SettingsColors.border,
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: ClipRRect(
        borderRadius: SettingsMetrics.cardBorderRadius,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: items,
        ),
      ),
    );
  }
}

/// Single-column hub or sub-screen navigation row with optional icon badge and trailing value.
class SettingsNavRow extends StatelessWidget {
  final IconData? icon;
  final Color? iconAccent;
  final String title;
  final String? subtitle;
  final String? trailingValue;
  final VoidCallback onTap;

  const SettingsNavRow({
    super.key,
    this.icon,
    this.iconAccent,
    required this.title,
    this.subtitle,
    this.trailingValue,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveIconColor = switch (iconAccent) {
      final value? => value,
      null => SettingsColors.textPrimary,
    };

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        highlightColor: SettingsColors.surfacePressed.withValues(alpha: 0.6),
        splashColor: SettingsColors.textPrimary.withValues(alpha: 0.06),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: SettingsMetrics.minRowHeight,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 14.0,
              vertical: 12.0,
            ),
            child: Row(
              children: [
                if (icon case final iconData?) ...[
                  Container(
                    width: SettingsMetrics.badgeSize,
                    height: SettingsMetrics.badgeSize,
                    decoration: BoxDecoration(
                      color: SettingsColors.surfaceElevated,
                      borderRadius: SettingsMetrics.badgeBorderRadius,
                    ),
                    child: Icon(
                      iconData,
                      size: 19.0,
                      color: effectiveIconColor,
                    ),
                  ),
                  const SizedBox(width: 14.0),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: SettingsColors.textPrimary,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w500,
                          letterSpacing: -0.1,
                        ),
                      ),
                      if (subtitle case final sub? when sub.isNotEmpty) ...[
                        const SizedBox(height: 2.0),
                        Text(
                          sub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: SettingsColors.textSecondary,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (trailingValue case final value? when value.isNotEmpty) ...[
                  const SizedBox(width: 8.0),
                  Text(
                    value,
                    style: const TextStyle(
                      color: SettingsColors.textSecondary,
                      fontSize: 13.0,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
                const SizedBox(width: 6.0),
                const Icon(
                  Icons.chevron_right_rounded,
                  size: 20.0,
                  color: SettingsColors.textMuted,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Clean grouped switch row adhering to >= 48dp touch ergonomics.
class SettingsToggleRow extends StatelessWidget {
  final Key? switchKey;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  const SettingsToggleRow({
    super.key,
    this.switchKey,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onChanged != null;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: enabled ? () => onChanged?.call(!value) : null,
        highlightColor: SettingsColors.surfacePressed.withValues(alpha: 0.6),
        splashColor: SettingsColors.onlineAccent.withValues(alpha: 0.08),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: SettingsMetrics.minRowHeight,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 16.0,
              vertical: 11.0,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          color: enabled
                              ? SettingsColors.textPrimary
                              : SettingsColors.textMuted,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w500,
                          letterSpacing: -0.1,
                        ),
                      ),
                      if (subtitle case final sub? when sub.isNotEmpty) ...[
                        const SizedBox(height: 2.0),
                        Text(
                          sub,
                          style: const TextStyle(
                            color: SettingsColors.textSecondary,
                            fontSize: 12.0,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 12.0),
                Switch(
                  key: switchKey,
                  value: value,
                  onChanged: onChanged,
                  activeThumbColor: Colors.black,
                  activeTrackColor: SettingsColors.onlineAccent,
                  inactiveThumbColor: SettingsColors.textSecondary,
                  inactiveTrackColor: SettingsColors.switchTrackOff,
                  trackOutlineColor: WidgetStateProperty.resolveWith((states) {
                    if (states.contains(WidgetState.selected)) {
                      return Colors.transparent;
                    }
                    return SettingsColors.switchOutlineOff;
                  }),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact key-value readout row with optional leading dot indicator.
class SettingsReadoutRow extends StatelessWidget {
  final String label;
  final String value;
  final Key? valueKey;
  final Color? indicatorColor;
  final Color? valueColor;

  const SettingsReadoutRow({
    super.key,
    required this.label,
    required this.value,
    this.valueKey,
    this.indicatorColor,
    this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 13.0),
      child: Row(
        children: [
          if (indicatorColor case final dotColor?) ...[
            Container(
              width: 8.0,
              height: 8.0,
              decoration: BoxDecoration(
                color: dotColor,
                borderRadius: BorderRadius.circular(2.0),
              ),
            ),
            const SizedBox(width: 10.0),
          ],
          Expanded(
            child: Text(
              label,
              style: const TextStyle(
                color: SettingsColors.textPrimary,
                fontSize: 14.0,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Text(
            value,
            key: valueKey,
            style: TextStyle(
              color: switch (valueColor) {
                final value? => value,
                null => SettingsColors.textSecondary,
              },
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

/// Interactive row for actions (`Clear cached audio`, `Remove all downloads`, `Log out`).
class SettingsActionRow extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool isDestructive;
  final bool isBusy;

  const SettingsActionRow({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.onTap,
    this.isDestructive = false,
    this.isBusy = false,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null && !isBusy;
    final foreground = !enabled
        ? SettingsColors.textMuted
        : isDestructive
            ? SettingsColors.danger
            : SettingsColors.textPrimary;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: enabled ? onTap : null,
        highlightColor: SettingsColors.surfacePressed.withValues(alpha: 0.6),
        splashColor: foreground.withValues(alpha: 0.08),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 54.0),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 16.0,
              vertical: 12.0,
            ),
            child: Row(
              children: [
                if (icon case final iconData?) ...[
                  Icon(iconData, size: 20.0, color: foreground),
                  const SizedBox(width: 12.0),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          color: foreground,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (subtitle case final sub? when sub.isNotEmpty) ...[
                        const SizedBox(height: 2.0),
                        Text(
                          sub,
                          style: const TextStyle(
                            color: SettingsColors.textSecondary,
                            fontSize: 12.0,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (isBusy)
                  const SizedBox(
                    width: 16.0,
                    height: 16.0,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.0,
                      color: SettingsColors.textSecondary,
                    ),
                  )
                else
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20.0,
                    color: enabled
                        ? SettingsColors.textMuted
                        : SettingsColors.textMuted.withValues(alpha: 0.45),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Rectangular segmented option selector (`8px` outer, `6px` active segment).
class SettingsSegmentedControl<T> extends StatelessWidget {
  final List<({T value, String label, Key? key})> options;
  final T selectedValue;
  final ValueChanged<T>? onChanged;

  const SettingsSegmentedControl({
    super.key,
    required this.options,
    required this.selectedValue,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onChanged != null;

    return Container(
      padding: const EdgeInsets.all(4.0),
      decoration: BoxDecoration(
        color: SettingsColors.surfaceElevated,
        borderRadius: SettingsMetrics.cardBorderRadius,
        border: Border.all(
          color: SettingsColors.border,
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: Row(
        children: [
          for (final option in options)
            Expanded(
              child: GestureDetector(
                key: option.key,
                onTap: enabled ? () => onChanged?.call(option.value) : null,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(vertical: 9.0),
                  decoration: BoxDecoration(
                    color: option.value == selectedValue
                        ? SettingsColors.groupSurface
                        : Colors.transparent,
                    borderRadius: SettingsMetrics.badgeBorderRadius,
                    border: option.value == selectedValue
                        ? Border.all(
                            color: SettingsColors.onlineAccent.withValues(
                              alpha: enabled ? 0.5 : 0.2,
                            ),
                            width: SettingsMetrics.borderWidth,
                          )
                        : null,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    option.label,
                    style: TextStyle(
                      color: !enabled
                          ? SettingsColors.textMuted
                          : option.value == selectedValue
                              ? SettingsColors.textPrimary
                              : SettingsColors.textSecondary,
                      fontSize: 13.0,
                      fontWeight: option.value == selectedValue
                          ? FontWeight.w600
                          : FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Calm placeholder container for sections reserved for upcoming settings.
class SettingsEmptySectionCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;

  const SettingsEmptySectionCard({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 14.0),
      decoration: BoxDecoration(
        color: SettingsColors.groupSurface,
        borderRadius: SettingsMetrics.cardBorderRadius,
        border: Border.all(
          color: SettingsColors.border,
          width: SettingsMetrics.borderWidth,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: SettingsMetrics.badgeSize,
            height: SettingsMetrics.badgeSize,
            decoration: BoxDecoration(
              color: SettingsColors.surfaceElevated,
              borderRadius: SettingsMetrics.badgeBorderRadius,
            ),
            child: Icon(icon, size: 18.0, color: SettingsColors.textSecondary),
          ),
          const SizedBox(width: 14.0),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: SettingsColors.textPrimary,
                    fontSize: 14.0,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 2.0),
                Text(
                  subtitle,
                  style: const TextStyle(
                    color: SettingsColors.textSecondary,
                    fontSize: 12.5,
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

/// Opens a crisp Figma-styled dark bottom sheet to select a [StreamQualityTier].
Future<StreamQualityTier?> showQualityPickerSheet(
  BuildContext context, {
  required String title,
  required String keyPrefix,
  required List<StreamQualityTier> tiers,
  required StreamQualityTier selectedTier,
  required bool isPremiumAccount,
  String? note,
}) {
  return showModalBottomSheet<StreamQualityTier>(
    context: context,
    backgroundColor: SettingsColors.groupSurface,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(SettingsMetrics.radiusSheetTop),
      ),
      side: BorderSide(
        color: SettingsColors.border,
        width: SettingsMetrics.borderWidth,
      ),
    ),
    builder: (sheetContext) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16.0, 12.0, 16.0, 20.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 34.0,
                  height: 4.0,
                  decoration: BoxDecoration(
                    color: SettingsColors.border,
                    borderRadius: BorderRadius.circular(2.0),
                  ),
                ),
              ),
              const SizedBox(height: 16.0),
              Text(
                title,
                style: const TextStyle(
                  color: SettingsColors.textPrimary,
                  fontSize: 17.0,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.2,
                ),
              ),
              if (note case final noteText? when noteText.isNotEmpty) ...[
                const SizedBox(height: 4.0),
                Text(
                  noteText,
                  style: const TextStyle(
                    color: SettingsColors.textSecondary,
                    fontSize: 12.5,
                  ),
                ),
              ],
              const SizedBox(height: 14.0),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: SettingsColors.scaffold,
                  borderRadius: SettingsMetrics.cardBorderRadius,
                  border: Border.all(
                    color: SettingsColors.border,
                    width: SettingsMetrics.borderWidth,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: SettingsMetrics.cardBorderRadius,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (int i = 0; i < tiers.length; i++) ...[
                        if (i > 0)
                          const Divider(
                            height: 1.0,
                            thickness: 1.0,
                            color: SettingsColors.divider,
                          ),
                        _QualitySheetTierRow(
                          key: ValueKey<String>('${keyPrefix}_${tiers[i].name}'),
                          tier: tiers[i],
                          isSelected: tiers[i] == selectedTier,
                          isLocked: tiers[i] == StreamQualityTier.veryHigh &&
                              !isPremiumAccount,
                          onTap: () => Navigator.of(sheetContext).pop(tiers[i]),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _QualitySheetTierRow extends StatelessWidget {
  final StreamQualityTier tier;
  final bool isSelected;
  final bool isLocked;
  final VoidCallback onTap;

  const _QualitySheetTierRow({
    super.key,
    required this.tier,
    required this.isSelected,
    required this.isLocked,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveSelected = isSelected && !isLocked;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: isLocked ? null : onTap,
        highlightColor: SettingsColors.surfacePressed.withValues(alpha: 0.6),
        splashColor: SettingsColors.onlineAccent.withValues(alpha: 0.08),
        child: Opacity(
          opacity: isLocked ? 0.50 : 1.0,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 58.0),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 14.0,
                vertical: 12.0,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Text(
                              tier.label,
                              style: const TextStyle(
                                color: SettingsColors.textPrimary,
                                fontSize: 14.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            if (isLocked) ...[
                              const SizedBox(width: 8.0),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6.0,
                                  vertical: 2.0,
                                ),
                                decoration: BoxDecoration(
                                  color: SettingsColors.surfaceElevated,
                                  borderRadius:
                                      SettingsMetrics.tagBorderRadius,
                                ),
                                child: const Text(
                                  'Requires Premium',
                                  style: TextStyle(
                                    color: SettingsColors.textSecondary,
                                    fontSize: 11.0,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2.0),
                        Text(
                          tier.subtitle,
                          style: const TextStyle(
                            color: SettingsColors.textSecondary,
                            fontSize: 12.0,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12.0),
                  if (isLocked)
                    const Icon(
                      Icons.lock_outline_rounded,
                      size: 18.0,
                      color: SettingsColors.textSecondary,
                    )
                  else
                    Icon(
                      effectiveSelected
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_unchecked_rounded,
                      size: 21.0,
                      color: effectiveSelected
                          ? SettingsColors.onlineAccent
                          : SettingsColors.textMuted,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
