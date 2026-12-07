import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/appstate.dart';
import '../../utils/utils.dart';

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
            const SizedBox(height: 8),
            const Text('Connect to your OneUp server to get started.', textAlign: TextAlign.center),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: () => showServerSetupDialog(context),
              child: const Text('Set up server'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Ask for the server address, verify the server answers, then save it
Future<void> showServerSetupDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const _ServerSetupDialog(),
  );
}

class _ServerSetupDialog extends StatefulWidget {
  const _ServerSetupDialog();

  @override
  State<_ServerSetupDialog> createState() => _ServerSetupDialogState();
}

class _ServerSetupDialogState extends State<_ServerSetupDialog> {
  final _controller = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final state = context.read<AppState>();
    final address = AppState.normalizeServerAddress(_controller.text);
    if (address.isEmpty) {
      setState(() => _error = 'Enter the server address');
      return;
    }

    setState(() { _busy = true; _error = null; });
    final error = await state.checkServer(address);
    if (!mounted) return;
    if (error != null) {
      setState(() { _busy = false; _error = error; });
      return;
    }

    await state.updateApiAddress(address);
    if (!mounted) return;
    Navigator.of(context).pop();
    utils.showSnackBarSuccess(context, 'Connected to $address');
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Connect to server'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Enter the address of your OneUp server.'),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            autofocus: true,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            autocorrect: false,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _connect(),
            decoration: InputDecoration(
              labelText: 'Server address',
              hintText: 'https://oneup-vpn.example.com',
              errorText: _error,
              errorMaxLines: 3,
              border: const OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Later'),
        ),
        FilledButton(
          onPressed: _busy ? null : _connect,
          child: _busy
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : const Text('Connect'),
        ),
      ],
    );
  }
}
