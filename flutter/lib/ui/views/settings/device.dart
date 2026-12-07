import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../providers/appstate.dart';
import '../../../utils/utils.dart';
import '../../widgets/input.dart';
import '../../widgets/pairing.dart';
import '../../widgets/section.dart';
import 'settings.dart';

/// Paired devices, with pairing of new ones; admin only
class DeviceView extends StatelessWidget {
  const DeviceView({super.key});

  @override
  Widget build(BuildContext context) {
    var state = context.watch<AppState>();
    final mobile = utils.isMobile(MediaQuery.of(context).size.width);
    var textStyle = Theme.of(context).textTheme.headlineSmall?.copyWith(fontSize: mobile ? 18 : null);

    return FutureBuilder(
      future: state.getDevices(context),
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        var devices = snapshot.data!;

        return Section(title: 'Devices',
          onEnterKey: () => _showAddDeviceDialog(context, state),
          onEscapeKey: () => state.setCurrentView(const SettingsView()),
          child: devices.isEmpty
            ? const Padding(
                padding: EdgeInsets.all(30),
                child: Text('No devices are paired yet', style: TextStyle(color: Colors.black54)),
              )
            : ScrollbarTheme(
            data: ScrollbarThemeData(
              thumbVisibility: WidgetStateProperty.all(true),
              trackVisibility: WidgetStateProperty.all(true),
            ),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: devices.length,
              itemBuilder: (_, index) {
                var device = devices[index];
                final lastSeen = device.lastSeenAt == null ? 'never' : _ago(device.lastSeenAt!);
                return ListTile(
                  leading: const Icon(size: 30, Icons.devices),
                  title: Text(device.name, style: textStyle),
                  subtitle: Text('Last seen: $lastSeen,  Paired: ${_date(device.createdAt)}'),

                  onTap: () => showDialog<String>(context: context,
                    builder: (dialogContext) => InputView(
                      title: 'Rename Device',
                      inputLabel: 'Device Name',
                      buttonName: 'Save',
                      initialValue: device.name,
                      onSubmit: (val, [String? val2, int? val3, bool? val4]) async {
                        await state.renameDevice(dialogContext, device.id, val.trim());
                      },
                    ),
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete, color: Colors.red),
                    tooltip: 'Remove device',
                    onPressed: () => _confirmRemove(context, state, device.id, device.name),
                  ),
                );
              },
            ),
          ),
          trailing: Padding(
            padding: const EdgeInsets.all(10),
            child: TextButton(
              child: Text('Add Device', style: TextStyle(fontSize: mobile ? 14 : 18)),
              style: ButtonStyle(
                backgroundColor: WidgetStateProperty.all(Colors.green),
                foregroundColor: WidgetStateProperty.all(Colors.white),
              ),
              onPressed: () => _showAddDeviceDialog(context, state),
            ),
          ),
        );
      },
    );
  }
}

String _date(DateTime value) {
  final local = value.toLocal();
  return '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}';
}

String _ago(DateTime value) {
  final elapsed = DateTime.now().difference(value);
  if (elapsed.inMinutes < 1) return 'just now';
  if (elapsed.inHours < 1) return '${elapsed.inMinutes} min ago';
  if (elapsed.inDays < 1) return '${elapsed.inHours} h ago';
  return _date(value);
}

/// Ask for the new device's name, create a pairing code and show it
void _showAddDeviceDialog(BuildContext context, AppState state) {
  showDialog<void>(context: context,
    builder: (dialogContext) => InputView(
      title: 'Add Device',
      inputLabel: 'Device Name',
      hintText: 'e.g. Kitchen tablet',
      buttonName: 'Create Code',
      onSubmit: (val, [String? val2, int? val3, bool? val4]) async {
        final code = await state.createPairingCode(dialogContext, val.trim());
        if (code == null || !dialogContext.mounted) return;
        Navigator.pop(dialogContext);
        if (context.mounted) await showPairingCodeDialog(context, state.serverAddress, code);
      },
    ),
  );
}

/// Removing a device signs it out immediately, so ask first
Future<void> _confirmRemove(BuildContext context, AppState state, int id, String name) async {
  final remove = await showDialog<bool>(context: context,
    builder: (dialogContext) => AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      title: Text('Remove $name?'),
      content: const Text('It will be signed out right away and need a new pairing code to return.'),
      actions: [
        TextButton(
          child: const Text('Cancel'),
          style: ButtonStyle(foregroundColor: WidgetStateProperty.all(Colors.black)),
          onPressed: () => Navigator.pop(dialogContext, false),
        ),
        TextButton(
          child: const Text('Remove'),
          style: ButtonStyle(
            backgroundColor: WidgetStateProperty.all(Colors.red),
            foregroundColor: WidgetStateProperty.all(Colors.white),
          ),
          onPressed: () => Navigator.pop(dialogContext, true),
        ),
      ],
    ),
  );
  if (remove == true && context.mounted) {
    await state.removeDevice(context, id);
  }
}
