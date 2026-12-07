import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/appstate.dart';
import '../../utils/utils.dart';
import 'input.dart';
import 'pairing.dart';

/// Shown in place of the normal views until the server is set up and, when the server requires
/// it, this device is paired. Opens the setup dialog automatically on first display and offers a
/// button to reopen it.
class ServerSetupPrompt extends StatefulWidget {
  const ServerSetupPrompt({super.key});

  @override
  State<ServerSetupPrompt> createState() => _ServerSetupPromptState();
}

class _ServerSetupPromptState extends State<ServerSetupPrompt> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) showServerSetupDialog(context);
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final title = state.deviceRemoved ? 'This device was removed'
      : kIsWeb ? 'This browser is not paired' : 'Set up this device';

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.phonelink_lock, size: 64, color: Colors.black38),
            const SizedBox(height: 16),
            Text(title, style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text('Pair it with a code from Settings > Devices on an admin device',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Colors.black54),
              textAlign: TextAlign.center),
            const SizedBox(height: 24),
            TextButton(
              style: ButtonStyle(
                backgroundColor: WidgetStateProperty.all(Colors.green),
                foregroundColor: WidgetStateProperty.all(Colors.white),
              ),
              onPressed: () => showServerSetupDialog(context),
              child: const Text('Pair Device'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Ask for the server address (not on web, which is served by the server) and a pairing code,
/// then connect and pair. The code may be left empty when the server doesn't require pairing.
///
/// - ***address*** pre-fills the server address, defaulting to the current one
Future<void> showServerSetupDialog(BuildContext context, {String? address}) {
  final state = context.read<AppState>();
  final current = address
    ?? (state.serverStatus == ServerStatus.ready || state.deviceRemoved ? state.apiAddress : null);

  Future<void> submit(BuildContext dialogContext, String address, String code) async {
    final error = await state.connect(address, code);
    if (!dialogContext.mounted) return;
    if (error != null) {
      utils.showSnackBarFailure(dialogContext, error);
      return;
    }
    Navigator.pop(dialogContext);
    utils.showSnackBarSuccess(dialogContext,
      state.isPaired ? 'Paired as ${state.deviceName}' : 'Connected to ${state.apiAddress}');
  }

  return showDialog<void>(context: context,
    builder: (dialogContext) => kIsWeb
      ? InputView(
          title: 'Pair This Browser',
          inputLabel: 'Pairing Code',
          hintText: 'XXXX-XXXX',
          buttonName: 'Pair',
          onSubmit: (code, [String? _1, int? _2, bool? _3]) => submit(dialogContext, '', code),
        )
      : InputView(
          title: 'Connect to Server',
          inputLabel: 'Server Address',
          hintText: 'https://oneup-vpn.example.com',
          initialValue: current,
          inputLabel2: 'Pairing Code',
          hintText2: 'XXXX-XXXX',
          buttonName: 'Connect',
          fillLabel: 'Scan',
          fillIcon: Icons.qr_code_scanner,
          onFill: canScanQr ? () => scanPairingQr(dialogContext) : null,
          onSubmit: (address, [String? code, int? _2, bool? _3]) =>
            submit(dialogContext, address, code ?? ''),
        ),
  );
}
