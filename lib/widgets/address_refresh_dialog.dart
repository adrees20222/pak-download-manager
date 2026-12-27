import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/address_refresh_session.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/url_sanitizer.dart';

/// Responsive Refresh Download Address decision sheet (ModalBottomSheet on
/// narrow screens `< 600dp`, focused `AlertDialog` on desktop) per P2-B / P3-B.
///
/// Surfaces exact RFC 9110 verification outcome, saved vs remaining bytes,
/// redacted candidate host, upfront bandwidth estimate for optional consented
/// "Verify existing download", manual Paste address, Choose another link,
/// Start fresh in a separate file, and Cancel (never deleting partial bytes!).
class AddressRefreshDialog extends StatefulWidget {
  final DownloadController controller;
  final DownloadItem item;
  final AddressRefreshSession session;
  final CandidateCapture? candidate;
  final Map<String, dynamic>? probeResult;
  final VoidCallback onChooseAnotherLink;
  final Future<void> Function(String pastedUrl) onSubmitPastedUrl;
  final ValueChanged<int> onResumed;

  const AddressRefreshDialog({
    super.key,
    required this.controller,
    required this.item,
    required this.session,
    this.candidate,
    this.probeResult,
    required this.onChooseAnotherLink,
    required this.onSubmitPastedUrl,
    required this.onResumed,
  });

  static Future<void> show(
    BuildContext context, {
    required DownloadController controller,
    required DownloadItem item,
    required AddressRefreshSession session,
    CandidateCapture? candidate,
    Map<String, dynamic>? probeResult,
    required VoidCallback onChooseAnotherLink,
    required Future<void> Function(String pastedUrl) onSubmitPastedUrl,
    required ValueChanged<int> onResumed,
  }) {
    final width = MediaQuery.of(context).size.width;
    final body = AddressRefreshDialog(
      controller: controller,
      item: item,
      session: session,
      candidate: candidate,
      probeResult: probeResult,
      onChooseAnotherLink: onChooseAnotherLink,
      onSubmitPastedUrl: onSubmitPastedUrl,
      onResumed: onResumed,
    );
    if (width < 600) {
      return showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(context).viewInsets.bottom,
          ),
          child: body,
        ),
      );
    }
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: body,
        ),
      ),
    );
  }

  @override
  State<AddressRefreshDialog> createState() => _AddressRefreshDialogState();
}

class _AddressRefreshDialogState extends State<AddressRefreshDialog> {
  final _pasteCtrl = TextEditingController();
  bool _showPasteField = false;
  bool _busy = false;
  String? _statusNote;

  @override
  void initState() {
    super.initState();
    _showPasteField = widget.candidate == null && widget.probeResult == null;
  }

  @override
  void dispose() {
    _pasteCtrl.dispose();
    super.dispose();
  }

  Future<void> _runVerifyExisting(String pinnedValidator) async {
    final cand = widget.candidate;
    if (cand == null || _busy) return;
    setState(() {
      _busy = true;
      _statusNote =
          'Verifying ${DownloadItem.formatBytes(widget.item.downloadedBytes)} against ${UrlSanitizer.safeHost(cand.url)}...';
    });
    final res = await widget.controller.verifyExistingAgainstCandidate(
      item: widget.item,
      candidateUrl: cand.url,
      pinnedValidator: pinnedValidator,
      userAgent: cand.userAgent,
      referer: cand.scopedReferer,
      cookies: cand.cookies,
    );
    if (!mounted) return;
    if (res['ok'] == true && res['verified_match'] == true) {
      final committed = await widget.controller.commitVerifiedRefreshAddress(
        sessionToken: widget.session.sessionToken,
        item: widget.item,
        newUrl: cand.url,
        userAgent: cand.userAgent,
        referer: cand.scopedReferer,
        cookies: cand.cookies,
        newValidator: pinnedValidator,
      );
      if (!mounted) return;
      if (committed) {
        Navigator.of(context).pop();
        widget.onResumed(widget.item.uiId);
        return;
      }
    }
    setState(() {
      _busy = false;
      _statusNote = (res['detail'] ?? res['error'] ??
              'Verification failed — original saved bytes were preserved.')
          .toString();
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final decision = widget.probeResult?['decision'] as Map<String, dynamic>?;
    final reason = _statusNote ??
        decision?['reason']?.toString() ??
        widget.probeResult?['error']?.toString() ??
        'Paste a fresh download address or open the original download page to generate a new link.';
    final canVerify = decision?['can_verify_existing'] == true;
    final pinnedValidator = decision?['pinned_validator']?.toString();
    final savedText = DownloadItem.formatBytes(widget.item.downloadedBytes);
    final totalText = widget.item.totalBytes != null
        ? DownloadItem.formatBytes(widget.item.totalBytes!)
        : 'Unknown size';
    final candHost = widget.candidate != null
        ? UrlSanitizer.safeHost(widget.candidate!.url)
        : '';

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.refresh_rounded, color: cs.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Refresh Download Address',
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: _busy ? null : () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.item.filename,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                Text(
                  'Saved safely: $savedText of $totalText',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (candHost.isNotEmpty)
                  Text(
                    'Candidate host: $candHost',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.secondaryContainer.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(reason, style: const TextStyle(fontSize: 13)),
          ),
          if (_busy) ...[
            const SizedBox(height: 12),
            const LinearProgressIndicator(),
          ],
          if (_showPasteField) ...[
            const SizedBox(height: 14),
            TextField(
              controller: _pasteCtrl,
              enabled: !_busy,
              decoration: InputDecoration(
                labelText: 'Paste new direct download URL',
                hintText: 'https://...',
                suffixIcon: IconButton(
                  tooltip: 'Paste from clipboard',
                  icon: const Icon(Icons.content_paste_rounded),
                  onPressed: _busy
                      ? null
                      : () async {
                          final clip = await Clipboard.getData(Clipboard.kTextPlain);
                          if (clip?.text != null) {
                            _pasteCtrl.text = clip!.text!.trim();
                          }
                        },
                ),
              ),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: _busy
                  ? null
                  : () async {
                      final u = _pasteCtrl.text.trim();
                      if (u.isEmpty) return;
                      Navigator.of(context).pop();
                      await widget.onSubmitPastedUrl(u);
                    },
              icon: const Icon(Icons.verified_outlined, size: 18),
              label: const Text('Verify & Resume'),
            ),
          ],
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (canVerify &&
                  pinnedValidator != null &&
                  pinnedValidator.isNotEmpty &&
                  widget.candidate != null)
                FilledButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _runVerifyExisting(pinnedValidator),
                  icon: const Icon(Icons.fact_check_outlined, size: 18),
                  label: Text(
                    'Verify existing download (up to $savedText)',
                  ),
                ),
              FilledButton.tonalIcon(
                onPressed: _busy
                    ? null
                    : () {
                        Navigator.of(context).pop();
                        widget.onChooseAnotherLink();
                      },
                icon: const Icon(Icons.public_rounded, size: 18),
                label: Text(
                  widget.candidate != null
                      ? 'Choose another link'
                      : 'Open original page',
                ),
              ),
              if (!_showPasteField)
                OutlinedButton.icon(
                  onPressed: _busy
                      ? null
                      : () => setState(() => _showPasteField = true),
                  icon: const Icon(Icons.link_rounded, size: 18),
                  label: const Text('Paste new address'),
                ),
              OutlinedButton.icon(
                onPressed: _busy
                    ? null
                    : () async {
                        final cand = widget.candidate;
                        final newId =
                            await widget.controller.startFreshInSeparateFile(
                          widget.item,
                          newUrl: cand?.url ?? _pasteCtrl.text.trim(),
                          userAgent: cand?.userAgent,
                          referer: cand?.scopedReferer,
                          cookies: cand?.cookies,
                        );
                        AddressRefreshCoordinator.shared
                            .cancelSession('Started separate fresh file');
                        if (context.mounted) {
                          Navigator.of(context).pop();
                          if (newId > 0) widget.onResumed(newId);
                        }
                      },
                icon: const Icon(Icons.file_copy_outlined, size: 18),
                label: const Text('Start fresh in separate file'),
              ),
              TextButton(
                onPressed: _busy
                    ? null
                    : () {
                        AddressRefreshCoordinator.shared
                            .cancelSession('Cancelled by user');
                        Navigator.of(context).pop();
                      },
                child: const Text('Cancel'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
