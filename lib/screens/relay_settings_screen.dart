import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:grid_frontend/services/relay_client.dart';
import 'package:grid_frontend/services/veilid_service.dart';
import 'package:unifiedpush/unifiedpush.dart';
import 'package:grid_frontend/services/diagnostics_log.dart';
import 'package:grid_frontend/styles/grid_colors.dart';
import 'package:grid_frontend/widgets/grid/grid_mono.dart';

/// Settings for the optional self-hosted relay (store-and-forward, E2E).
class RelaySettingsScreen extends StatefulWidget {
  const RelaySettingsScreen({super.key});

  @override
  State<RelaySettingsScreen> createState() => _RelaySettingsScreenState();
}

class _RelaySettingsScreenState extends State<RelaySettingsScreen> {
  final _server = TextEditingController(text: 'https://');
  final _joinCode = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _server.dispose();
    _joinCode.dispose();
    super.dispose();
  }

  Future<void> _rotateCode(RelayClient relay) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Create a new invite code?'),
        content: const Text(
            'The current code stops working for new devices. Devices that are '
            'already connected keep working.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Create new code')),
        ],
      ),
    );
    if (ok != true) return;
    await _run(() async {
      await relay.rotate();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('New invite code ready — share it with your devices')));
      }
    });
  }

  String _shortAddress(String address) {
    final tail = address.split(':').last;
    return tail.length <= 8 ? tail : '…${tail.substring(tail.length - 8)}';
  }

  Future<void> _showDevices(RelayClient relay) async {
    List<Map<String, dynamic>> members;
    try {
      members = await relay.members();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Could not load devices: $e')));
      }
      return;
    }
    final me = await VeilidService.instance.myAddress();
    final self = members.where((m) => m['address'] == me).toList();
    final isAdmin = self.isNotEmpty && self.first['role'] == 'admin';
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Devices'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final m in members)
                ListTile(
                  dense: true,
                  title: Text(_shortAddress(m['address'] as String? ?? '')),
                  subtitle: Text(
                      '${m['role'] ?? 'member'}${m['revoked'] == true ? ' · removed' : ''}'),
                  trailing: !isAdmin || m['address'] == me
                      ? null
                      : m['revoked'] == true
                          ? TextButton(
                              onPressed: () => _unrevokeDevice(
                                  relay, m['address'] as String),
                              child: const Text('Allow'),
                            )
                          : TextButton(
                              onPressed: () => _revokeDevice(
                                  relay, m['address'] as String),
                              child: const Text('Remove'),
                            ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Close')),
        ],
      ),
    );
  }

  Future<void> _revokeDevice(RelayClient relay, String address) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove this device?'),
        content: const Text(
            'It loses relay access immediately. A new invite code is created '
            'so it cannot simply re-join.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Remove')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await relay.revoke(address);
      if (!mounted) return;
      setState(() {});
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Device removed — new invite code ready')));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Remove failed: $e')));
      }
    }
  }

  Future<void> _unrevokeDevice(RelayClient relay, String address) async {
    try {
      await relay.unrevoke(address);
      if (!mounted) return;
      setState(() {});
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Device allowed — it can join with the current code')));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Allow failed: $e')));
      }
    }
  }

  Future<void> _setupPush(RelayClient relay) async {
    try {
      final distributors = await UnifiedPush.getDistributors();
      if (distributors.isEmpty) {
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Install a push distributor'),
            content: const Text(
                'Instant push needs a UnifiedPush distributor. Install ntfy '
                '(F-Droid or GitHub, not the Play build) and come back here.'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('OK')),
            ],
          ),
        );
        return;
      }
      final ntfy = distributors.firstWhere(
          (d) => d.toLowerCase().contains('ntfy') ||
              d.toLowerCase().contains('heckel'),
          orElse: () => distributors.first);
      await UnifiedPush.saveDistributor(ntfy);
      await UnifiedPush.registerApp('veilgrid');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Push distributor selected — registering…')));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Push setup failed: $e')));
      }
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final relay = RelayClient.instance;
    final c = context.gridColors;
    return Scaffold(
      appBar: AppBar(title: const Text('Relay')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'Optional self-hosted relay for store-and-forward of locations '
            'and delivery receipts. Everything is encrypted on the device; '
            'the relay only holds ciphertext.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          if (!relay.configured) ...[
            Text('Create a family',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            TextField(
              controller: _server,
              decoration: const InputDecoration(
                labelText: 'Relay URL',
                hintText: 'https://relay.example.com',
                border: OutlineInputBorder(),
              ),
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _run(() async {
                        await relay.createFamily(_server.text.trim());
                      }),
              child: const Text('Create family'),
            ),
            const SizedBox(height: 24),
            Text('Join a family',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            TextField(
              controller: _joinCode,
              decoration: const InputDecoration(
                labelText: 'Invite code',
                border: OutlineInputBorder(),
              ),
              maxLines: 3,
              minLines: 1,
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => _run(() async {
                        await relay.join(_joinCode.text.trim());
                      }),
              child: const Text('Join'),
            ),
          ] else ...[
            Card(
              child: ListTile(
                leading: Icon(Icons.dns_outlined, color: c.mint),
                title: const Text('Family connected'),
                subtitle: GridMono(
                    relay.familyId ?? '', size: 10, uppercase: false, maxLines: 1),
              ),
            ),
            SwitchListTile(
              title: const Text('Use relay'),
              subtitle: const Text(
                  'Relay locations and receipts while the app runs'),
              value: relay.enabled,
              onChanged: _busy
                  ? null
                  : (v) => _run(() => relay.setEnabled(v)),
            ),
            const SizedBox(height: 8),
            Text('Invite code (share to add another device)',
                style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 4),
            Text(
              'This code contains the family key and the invite token. Anyone '
              'who has it can read the family\'s encrypted updates and add a '
              'device. Keep it private.',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: c.danger),
            ),
            const SizedBox(height: 6),
            SelectableText(
              relay.encodeCode(),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                  ),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.copy_rounded, size: 18),
              label: const Text('Copy invite code'),
              onPressed: () async {
                await Clipboard.setData(
                    ClipboardData(text: relay.encodeCode()));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Invite code copied')));
                }
              },
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.autorenew_rounded, size: 18),
              label: const Text('New invite code'),
              onPressed: _busy ? null : () => _rotateCode(relay),
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.notifications_active_outlined, size: 18),
              label: Text(relay.pushEndpoint == null
                  ? 'Set up instant push'
                  : 'Instant push active'),
              onPressed: relay.pushEndpoint != null
                  ? null
                  : () => _setupPush(relay),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.devices_other_rounded, size: 18),
              label: const Text('Manage devices'),
              onPressed: _busy ? null : () => _showDevices(relay),
            ),
            const SizedBox(height: 24),
            TextButton.icon(
              icon: Icon(Icons.link_off, color: c.danger),
              label: Text('Leave relay', style: TextStyle(color: c.danger)),
              onPressed: _busy
                  ? null
                  : () => _run(() async {
                        await relay.clear();
                      }),
            ),
          ],
        ],
      ),
    );
  }
}
