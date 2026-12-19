import 'package:flutter/material.dart';

import '../../../core/constants/app_colors.dart';
import '../models/attendance_export_row.dart';
import '../services/attendance_export_service.dart';

/// Opens a bottom sheet letting the user choose CSV (.csv) or Excel (.xlsx),
/// runs the export via [exportService], and displays clear feedback.
Future<void> showAttendanceExportSheet({
  required BuildContext context,
  required AttendanceExportScope scope,
  required AttendanceExportService exportService,
  String? eventId,
  String? eventLabel,
}) async {
  if (exportService.isExporting) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('An export is already in progress. Please wait.'),
      ),
    );
    return;
  }

  final selectedFormat = await showModalBottomSheet<AttendanceExportFormat>(
    context: context,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (sheetCtx) {
      final subtitle = scope == AttendanceExportScope.arrivals
          ? 'Export all verified festival gate arrivals'
          : (eventLabel != null && eventLabel.isNotEmpty
              ? 'Export checked-in participants for $eventLabel'
              : 'Export checked-in participants across all events');

      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppColors.borderLight,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                'Export Attendance',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 13,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 18),
              _ExportFormatTile(
                icon: Icons.table_chart_rounded,
                color: AppColors.electricBlue,
                title: 'CSV (.csv)',
                subtitle: 'Universal spreadsheet format (UTF-8)',
                onTap: () => Navigator.of(sheetCtx).pop(AttendanceExportFormat.csv),
              ),
              const SizedBox(height: 10),
              _ExportFormatTile(
                icon: Icons.grid_on_rounded,
                color: AppColors.success,
                title: 'Excel (.xlsx)',
                subtitle: 'Microsoft Excel / Google Sheets workbook',
                onTap: () => Navigator.of(sheetCtx).pop(AttendanceExportFormat.xlsx),
              ),
            ],
          ),
        ),
      );
    },
  );

  if (selectedFormat == null || !context.mounted) return;

  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    const SnackBar(
      content: Row(
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
          ),
          SizedBox(width: 12),
          Text('Preparing attendance export...'),
        ],
      ),
      duration: Duration(seconds: 30),
    ),
  );

  final result = scope == AttendanceExportScope.arrivals
      ? await exportService.exportArrivals(format: selectedFormat)
      : await exportService.exportEventAttendance(
          eventId: eventId,
          eventLabel: eventLabel,
          format: selectedFormat,
        );

  if (!context.mounted) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Text(result.message),
      backgroundColor: result.success
          ? AppColors.success
          : (result.isEmpty ? AppColors.warning : AppColors.error),
    ),
  );
}

/// Reusable download icon button for AppBars and dashboard headers.
class AttendanceExportButton extends StatelessWidget {
  final AttendanceExportScope scope;
  final AttendanceExportService exportService;
  final String? eventId;
  final String? eventLabel;
  final Color? iconColor;

  const AttendanceExportButton({
    super.key,
    required this.scope,
    required this.exportService,
    this.eventId,
    this.eventLabel,
    this.iconColor,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(Icons.download_rounded, color: iconColor),
      tooltip: 'Export Attendance',
      onPressed: () => showAttendanceExportSheet(
        context: context,
        scope: scope,
        exportService: exportService,
        eventId: eventId,
        eventLabel: eventLabel,
      ),
    );
  }
}

class _ExportFormatTile extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _ExportFormatTile({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.background,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.borderLight),
          ),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: color.withAlpha(25),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: color, size: 22),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.chevron_right_rounded,
                color: AppColors.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
