import 'dart:async';

import 'package:flutter/material.dart';
import 'package:grid_frontend/utilities/geo_math.dart';
import 'package:grid_frontend/services/contact_situation.dart';
import 'package:grid_frontend/services/location_manager.dart';
import 'package:grid_frontend/services/units_controller.dart';
import 'package:grid_frontend/styles/grid_colors.dart';
import 'package:grid_frontend/services/veilid_service.dart';
import 'package:grid_frontend/utilities/time_ago_formatter.dart';
import 'package:grid_frontend/widgets/grid/grid_mono.dart';
import 'package:grid_frontend/widgets/grid/grid_sheet.dart';

/// Bottom sheet showing a contact's details and the per-contact sharing toggle.
/// Shared by the Contacts list and the map's marker tap.
class ContactDetailSheet extends StatefulWidget {
  const ContactDetailSheet({super.key, required this.address});

  final String address;

  @override
  State<ContactDetailSheet> createState() => _ContactDetailSheetState();
}

class _ContactDetailSheetState extends State<ContactDetailSheet> {
  bool _paused = false;
  StreamSubscription<Map<String, dynamic>>? _locationSub;
  DateTime _lastRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _paused = VeilidService.instance.isContactPaused(widget.address);
    _locationSub = VeilidService.instance.locationUpdates.listen((_) {
      if (!mounted) return;
      final now = DateTime.now();
      if (now.difference(_lastRefresh).inSeconds < 2) return;
      _lastRefresh = now;
      setState(() {});
    });
  }

  @override
  void dispose() {
    _locationSub?.cancel();
    super.dispose();
  }

  String get _short {
    final parts = widget.address.split(':');
    return parts.length >= 2 ? parts[1] : widget.address;
  }

  String get _name =>
      VeilidService.instance.getContactName(widget.address) ?? _short;

  Future<void> _editName() async {
    final controller =
        TextEditingController(text: VeilidService.instance.getContactName(widget.address) ?? '');
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit name'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(labelText: 'Name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (name == null) return;
    await VeilidService.instance.setContactName(widget.address, name);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final loc = VeilidService.instance.contactLocations[widget.address];
    final c = context.gridColors;
    final situation = contactSituationFor(widget.address);
    String? status;
    IconData? statusIcon;
    if (situation != null) {
      status = situation.fullLabel;
      statusIcon = situation.moving
          ? Icons.directions_car
          : situation.placeName != null
              ? Icons.place_outlined
              : Icons.pause_circle_outline;
    }

    String? lastSeen;
    DateTime? lastFixAt;
    String? distance;
    int? battery;
    bool charging = false;
    if (loc != null) {
      final rawBattery = loc['battery'];
      if (rawBattery is num) {
        final value = rawBattery.round();
        if (value >= 0 && value <= 100) battery = value;
      }
      charging = loc['charging'] == true;
      final ts = loc['ts'];
      lastSeen = ts is DateTime ? ts.toIso8601String() : null;
      lastFixAt = ts is DateTime ? ts : null;
      final lat = (loc['lat'] as num?)?.toDouble();
      final lng = (loc['lng'] as num?)?.toDouble();
      final me = LocationManager.instance.currentLatLng;
      if (lat != null && lng != null && me != null) {
        final m =
            distanceMeters(me.latitude, me.longitude, lat, lng);
        distance = formatDistance(m);
      }
    }

    return GridSheetContainer(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GridSheetHeader(
              title: _name,
              onClose: () => Navigator.of(context).pop(),
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: GridMono(widget.address,
                      size: 10,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      uppercase: false),
                ),
                IconButton(
                  icon: const Icon(Icons.edit_outlined, size: 18),
                  tooltip: 'Edit name',
                  onPressed: _editName,
                ),
              ],
            ),
            if (status != null) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  Icon(statusIcon, size: 15, color: c.mint),
                  const SizedBox(width: 6),
                  Text(status,
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: c.text2)),
                ],
              ),
            ],
            if (battery != null) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  Icon(
                    charging
                        ? Icons.battery_charging_full
                        : Icons.battery_std_outlined,
                    size: 15,
                    color: battery <= 20 && !charging ? c.danger : c.mint,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '$battery%${charging ? ' · charging' : ''}',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: battery <= 20 && !charging ? c.danger : c.text2),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                _infoTile(context, 'Last seen',
                    lastSeen == null ? '—' : TimeAgoFormatter.format(lastSeen)),
                const SizedBox(width: 16),
                _infoTile(context, 'Distance', distance ?? '—'),
                const SizedBox(width: 16),
                _infoTile(
                    context,
                    'Delivered',
                    VeilidService.instance.deliveryAt(widget.address) == null
                        ? '—'
                        : TimeAgoFormatter.format(VeilidService.instance
                            .deliveryAt(widget.address)!
                            .toIso8601String())),
              ],
            ),
            if (lastFixAt != null &&
                DateTime.now().difference(lastFixAt).inMinutes >= 10) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  Icon(Icons.schedule, size: 15, color: c.danger),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'No updates for '
                      '${DateTime.now().difference(lastFixAt).inMinutes}m — '
                      'they may be parked or offline.',
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.danger),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Share my location'),
              subtitle: const Text(
                  'Stop or resume sharing your live location with this contact'),
              value: !_paused,
              onChanged: (v) async {
                setState(() => _paused = !v);
                await VeilidService.instance
                    .setContactPaused(widget.address, !v);
              },
            ),
            const SizedBox(height: 4),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.person_remove_outlined,
                  color: Theme.of(context).colorScheme.error),
              title: Text('Remove contact',
                  style:
                      TextStyle(color: Theme.of(context).colorScheme.error)),
              subtitle: const Text(
                  'Unlink, stop sharing, and forget their last location'),
              onTap: _confirmRemove,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmRemove() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Remove $_name?'),
        content: const Text(
            'You will stop sharing with them and they will stop appearing on '
            'your map. Their stored location on this device is deleted. '
            'Re-linking requires their QR code again.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final nav = Navigator.of(context);
    await VeilidService.instance.removeContact(widget.address);
    nav.pop();
  }

  Widget _infoTile(BuildContext context, String label, String value) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label.toUpperCase(),
              style: TextStyle(
                  fontSize: 10,
                  letterSpacing: 0.6,
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
          const SizedBox(height: 4),
          Text(value, style: Theme.of(context).textTheme.titleMedium),
        ],
      ),
    );
  }
}
