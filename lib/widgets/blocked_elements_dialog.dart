import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/element_rules_service.dart';

/// Dialog to inspect, undo, delete, or reset custom Element Picker rules
/// and per-site Shield exceptions.
class BlockedElementsDialog extends StatelessWidget {
  final ElementRulesService service;
  final String currentHost;
  final VoidCallback? onRulesChanged;

  const BlockedElementsDialog({
    super.key,
    required this.service,
    required this.currentHost,
    this.onRulesChanged,
  });

  static Future<void> show(
    BuildContext context, {
    required ElementRulesService service,
    required String currentHost,
    VoidCallback? onRulesChanged,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => BlockedElementsDialog(
        service: service,
        currentHost: currentHost,
        onRulesChanged: onRulesChanged,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final siteRules = service.allRulesForHost(currentHost);
        final allRules = [
          ...service.permanentRules,
          ...service.temporaryRules,
        ];
        final disabledHosts = service.disabledHosts.toList()..sort();

        return DefaultTabController(
          length: 2,
          child: AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.shield_outlined),
                SizedBox(width: 8),
                Expanded(child: Text('Manage Shield & Element Rules')),
              ],
            ),
            content: SizedBox(
              width: 520,
              height: 390,
              child: Column(
                children: [
                  TabBar(
                    tabs: [
                      Tab(
                        text: currentHost.isNotEmpty
                            ? 'This Site (${siteRules.length})'
                            : 'Blocked Elements (${allRules.length})',
                      ),
                      Tab(text: 'All Rules & Allowlist (${allRules.length + disabledHosts.length})'),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: TabBarView(
                      children: [
                        _buildRuleList(
                          context,
                          currentHost.isNotEmpty ? siteRules : allRules,
                          emptyText: currentHost.isNotEmpty
                              ? 'No custom blocked elements on $currentHost.'
                              : 'No custom blocked elements yet.',
                        ),
                        ListView(
                          children: [
                            if (allRules.isNotEmpty) ...[
                              const Padding(
                                padding: EdgeInsets.symmetric(vertical: 4),
                                child: Text(
                                  'Blocked Elements',
                                  style: TextStyle(fontWeight: FontWeight.w600),
                                ),
                              ),
                              ...allRules.map((r) => _buildRuleTile(r)),
                            ],
                            if (disabledHosts.isNotEmpty) ...[
                              const Divider(),
                              const Padding(
                                padding: EdgeInsets.symmetric(vertical: 4),
                                child: Text(
                                  'Sites with Shield Turned Off',
                                  style: TextStyle(fontWeight: FontWeight.w600),
                                ),
                              ),
                              ...disabledHosts.map(
                                (h) => ListTile(
                                  dense: true,
                                  leading: const Icon(Icons.shield_outlined, size: 18),
                                  title: Text(h),
                                  trailing: TextButton(
                                    onPressed: () async {
                                      await service.toggleHostDisabled(h);
                                      onRulesChanged?.call();
                                    },
                                    child: const Text('Re-Enable'),
                                  ),
                                ),
                              ),
                            ],
                            if (allRules.isEmpty && disabledHosts.isEmpty)
                              const Padding(
                                padding: EdgeInsets.all(24),
                                child: Center(
                                  child: Text('No custom element rules or site exceptions.'),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              if (currentHost.isNotEmpty && siteRules.isNotEmpty)
                TextButton(
                  onPressed: () async {
                    await service.resetHostRules(currentHost);
                    onRulesChanged?.call();
                  },
                  child: const Text('Reset Site Rules'),
                ),
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Done'),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildRuleList(
    BuildContext context,
    List<BlockedElementRule> rules, {
    required String emptyText,
  }) {
    if (rules.isEmpty) {
      return Center(child: Text(emptyText, textAlign: TextAlign.center));
    }
    return ListView.builder(
      itemCount: rules.length,
      itemBuilder: (_, i) => _buildRuleTile(rules[i]),
    );
  }

  Widget _buildRuleTile(BlockedElementRule r) {
    return ListTile(
      dense: true,
      leading: Icon(
        r.temporary ? Icons.timer_outlined : Icons.block_rounded,
        size: 18,
      ),
      title: Text(
        r.selector,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
      ),
      subtitle: Text(
        '${r.host} • ${r.temporary ? 'Session only' : 'Permanent'}${r.networkRule != null ? ' • +Network block' : ''}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 11),
      ),
      trailing: IconButton(
        tooltip: 'Undo / Remove',
        icon: const Icon(Icons.undo_rounded, size: 18),
        onPressed: () async {
          await service.removeRule(r.id);
          onRulesChanged?.call();
        },
      ),
    );
  }
}
