import 'dart:io';
import 'package:flutter/material.dart';
import 'apk_downloader.dart';
import 'apk_installer.dart';
import 'update_model.dart';

class UpdateDialog extends StatefulWidget {
  final AppReleaseInfo releaseInfo;
  final ApkDownloader Function()? downloaderFactory;

  const UpdateDialog(
      {super.key, required this.releaseInfo, this.downloaderFactory});

  static Future<void> show(BuildContext context, AppReleaseInfo releaseInfo) {
    return showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => UpdateDialog(releaseInfo: releaseInfo),
    );
  }

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  bool _isDownloading = false;
  double _progress = 0.0;
  String _statusText = '';
  String? _errorMessage;
  String? _infoMessage;
  File? _verifiedApkFile;
  CancellationToken? _cancelToken;

  @override
  void dispose() {
    _cancelToken?.cancel();
    super.dispose();
  }

  void _startDownload() async {
    setState(() {
      _isDownloading = true;
      _progress = 0.0;
      _statusText = 'Starting download...';
      _errorMessage = null;
      _infoMessage = null;
      _verifiedApkFile = null;
      _cancelToken = CancellationToken();
    });
    final token = _cancelToken!;

    final downloader = widget.downloaderFactory?.call() ?? ApkDownloader();

    try {
      final file = await downloader.downloadAndVerifyApk(
        url: widget.releaseInfo.apkDownloadUrl,
        expectedSha256: widget.releaseInfo.expectedSha256,
        cancelToken: token,
        onProgress: (p) {
          if (mounted && !token.isCancelled && identical(_cancelToken, token)) {
            setState(() {
              _progress = p.progress;
              final recMb =
                  (p.receivedBytes / (1024 * 1024)).toStringAsFixed(1);
              final totMb = (p.totalBytes / (1024 * 1024)).toStringAsFixed(1);
              _statusText =
                  'Downloading: $recMb MB / $totMb MB (${(p.progress * 100).toInt()}%)';
            });
          }
        },
      );

      if (!mounted || token.isCancelled || !identical(_cancelToken, token)) {
        await file.delete();
        return;
      }

      setState(() {
        _isDownloading = false;
        _verifiedApkFile = file;
        _statusText = 'SHA-256 verification successful. Launching installer...';
      });

      // Automatically launch the native system installer
      await _installVerifiedApk();
    } on ChecksumMismatchException {
      if (mounted && identical(_cancelToken, token)) {
        setState(() {
          _isDownloading = false;
          _errorMessage =
              'Security Warning: SHA-256 Checksum Mismatch!\nThe downloaded APK was deleted and will not be installed.';
        });
      }
    } catch (e) {
      if (!mounted || !identical(_cancelToken, token)) return;
      if (token.isCancelled) {
        setState(() {
          _isDownloading = false;
          _statusText = 'Download cancelled';
          _errorMessage = null;
        });
      } else {
        setState(() {
          _isDownloading = false;
          _errorMessage =
              'Could not download or verify the update. Please try again.';
        });
      }
    }
  }

  Future<void> _installVerifiedApk() async {
    final file = _verifiedApkFile;
    if (file == null) return;
    setState(() {
      _errorMessage = null;
      _infoMessage = 'Opening Android installer...';
    });
    final result = await ApkInstaller.installApk(file);
    if (!mounted) return;
    if (result.success) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _infoMessage = null;
        _errorMessage = result.message;
      });
    }
  }

  Future<void> _shareVerifiedApk() async {
    final file = _verifiedApkFile;
    if (file == null) return;
    await ApkInstaller.shareVerifiedApk(file);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sizeMb =
        (widget.releaseInfo.apkSize / (1024 * 1024)).toStringAsFixed(1);

    return PopScope(
      canPop: !_isDownloading,
      child: Dialog(
        backgroundColor: cs.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: cs.outlineVariant),
        ),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 440),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        Icons.system_update_rounded,
                        color: cs.onPrimaryContainer,
                        size: 24,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Update Available',
                            style: TextStyle(
                              color: cs.onSurface,
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.3,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Version ${widget.releaseInfo.versionName} (Build ${widget.releaseInfo.buildNumber})',
                            style: TextStyle(
                              color: cs.onSurfaceVariant,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: cs.outlineVariant),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Download Size',
                            style: TextStyle(
                                color: cs.onSurfaceVariant, fontSize: 13),
                          ),
                          Text(
                            '$sizeMb MB',
                            style: TextStyle(
                                color: cs.onSurface,
                                fontSize: 13,
                                fontWeight: FontWeight.w500),
                          ),
                        ],
                      ),
                      if (widget.releaseInfo.releaseNotes.isNotEmpty) ...[
                        Divider(height: 20, color: cs.outlineVariant),
                        Text(
                          'Release Notes',
                          style: TextStyle(
                              color: cs.onSurfaceVariant,
                              fontSize: 12,
                              fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 120),
                          child: SingleChildScrollView(
                            child: Text(
                              widget.releaseInfo.releaseNotes,
                              style: TextStyle(
                                color: cs.onSurface,
                                fontSize: 12,
                                height: 1.4,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (widget.releaseInfo.expectedSha256 != null) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Icon(Icons.shield_outlined, size: 14, color: cs.primary),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          'SHA-256 check enabled',
                          style: TextStyle(
                            color: cs.onSurfaceVariant,
                            fontSize: 11,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (_isDownloading) ...[
                  const SizedBox(height: 20),
                  LinearProgressIndicator(
                    value: _progress > 0 ? _progress : null,
                    backgroundColor: cs.surfaceContainerHighest,
                    valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                    borderRadius: BorderRadius.circular(4),
                    minHeight: 6,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _statusText,
                    style: TextStyle(
                      color: cs.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ],
                if (_infoMessage != null) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(8),
                      border:
                          Border.all(color: cs.primary.withValues(alpha: 0.35)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.verified_user_outlined,
                            color: cs.onPrimaryContainer, size: 16),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _infoMessage!,
                            style: TextStyle(
                                color: cs.onPrimaryContainer, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (_errorMessage != null) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: cs.errorContainer,
                      borderRadius: BorderRadius.circular(8),
                      border:
                          Border.all(color: cs.error.withValues(alpha: 0.35)),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.error_outline,
                            color: cs.onErrorContainer, size: 16),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _errorMessage!,
                            style: TextStyle(
                                color: cs.onErrorContainer, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 24),
                OverflowBar(
                  alignment: MainAxisAlignment.end,
                  spacing: 8,
                  overflowSpacing: 8,
                  children: [
                    if (!_isDownloading) ...[
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        style: TextButton.styleFrom(
                          foregroundColor: cs.onSurfaceVariant,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 12),
                        ),
                        child: const Text('Later'),
                      ),
                      if (_verifiedApkFile != null)
                        IconButton(
                          icon: Icon(Icons.share_outlined,
                              color: cs.onSurfaceVariant),
                          tooltip: 'Share APK',
                          onPressed: _shareVerifiedApk,
                        ),
                      FilledButton(
                        onPressed: _verifiedApkFile == null
                            ? _startDownload
                            : _installVerifiedApk,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 20, vertical: 12),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                        child: Text(
                          _verifiedApkFile == null
                              ? 'Update Now'
                              : 'Install Update',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ] else
                      TextButton(
                        onPressed: () {
                          _cancelToken?.cancel();
                          setState(() {
                            _isDownloading = false;
                            _statusText = 'Download cancelled';
                            _errorMessage = null;
                          });
                        },
                        style: TextButton.styleFrom(
                          foregroundColor: cs.error,
                        ),
                        child: const Text('Cancel Download'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
