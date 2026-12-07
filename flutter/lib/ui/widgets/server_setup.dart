import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/appstate.dart';
import '../../utils/utils.dart';
import 'input.dart';

/// Shown in place of the normal views until a server address has been configured. Opens the
/// setup dialog automatically on first display and offers a button to reopen it.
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
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.dns_outlined, size: 64, color: Colors.black38),
            const SizedBox(height: 16),
            Text('No server configured', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 24),
            TextButton(
              style: ButtonStyle(
                backgroundColor: WidgetStateProperty.all(Colors.green),
                foregroundColor: WidgetStateProperty.all(Colors.white),
              ),
              onPressed: () => showServerSetupDialog(context),
              child: const Text('Set Up Server'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Ask for the server address, verify the server answers, then save it
Future<void> showServerSetupDialog(BuildContext context) {
  final state = context.read<AppState>();
  return showDialog<void>(context: context,
    builder: (dialogContext) => InputView(
      title: 'Connect to Server',
      inputLabel: 'Server Address',
      hintText: 'https://oneup-vpn.example.com',
      buttonName: 'Connect',
      onSubmit: (val, [String? _1, int? _2, bool? _3]) async {
        final address = AppState.normalizeServerAddress(val);
        if (address.isEmpty) {
          utils.showSnackBarFailure(dialogContext, 'Server address cannot be empty');
          return;
        }

        final error = await state.checkServer(address);
        if (!dialogContext.mounted) return;
        if (error != null) {
          utils.showSnackBarFailure(dialogContext, error);
          return;
        }

        await state.updateApiAddress(address);
        if (!dialogContext.mounted) return;
        Navigator.pop(dialogContext);
        utils.showSnackBarSuccess(dialogContext, 'Connected to $address');
      },
    ));
}
