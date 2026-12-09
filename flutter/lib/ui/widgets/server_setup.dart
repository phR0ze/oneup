import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../const.dart';
import '../../providers/appstate.dart';
import '../../utils/utils.dart';
import 'back_handler.dart';
import 'pairing.dart';

/// Shown in place of the normal views until this app is connected: on first launch, when the
/// server is new and waits to be set up, or when it requires pairing and this device isn't
/// paired. Opens the connect dialog automatically on first display and offers a button to reopen it.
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
    const pairText = 'Pair it with a code from Settings > Devices';
    final (icon, title, text, button) = switch (state) {
      _ when state.serverStatus == ServerStatus.setup => (Icons.admin_panel_settings,
        'Set up this server', 'Create the admin account with the setup key from the server log',
        'Set Up'),
      _ when state.deviceRemoved => (Icons.phonelink_lock, 'This device was removed', pairText,
        'Pair Device'),
      _ when !state.hasServer => (Icons.dns, 'Welcome to OneUp',
        'Connect to your OneUp server to get started', 'Connect'),
      _ => (Icons.phonelink_lock, kIsWeb ? 'This browser is not paired' : 'Pair this device',
        pairText, 'Pair Device'),
    };

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 64, color: Colors.black38),
            const SizedBox(height: 16),
            Text(title, style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(text,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Colors.black54),
              textAlign: TextAlign.center),
            const SizedBox(height: 24),
            TextButton(
              style: ButtonStyle(
                backgroundColor: WidgetStateProperty.all(Colors.green),
                foregroundColor: WidgetStateProperty.all(Colors.white),
              ),
              onPressed: () => showServerSetupDialog(context),
              child: Text(button),
            ),
          ],
        ),
      ),
    );
  }
}

/// Connect to a server the way self-hosted apps usually do: ask only for its address (not on
/// web, which is served by the server), check what the server needs, then show just that:
/// - a new server: its setup key and the admin account to create, which also pairs this device
/// - a server that requires pairing, or a new pairing on the current server: a pairing code
/// - an open server: nothing, it connects right away
///
/// - ***address*** checks this address right away, defaulting to the current server
Future<void> showServerSetupDialog(BuildContext context, {String? address}) {
  final state = context.read<AppState>();
  final initial = kIsWeb ? '' : address ?? (state.hasServer ? state.apiAddress : null);
  return showDialog<void>(context: context,
    builder: (_) => _ConnectDialog(initialAddress: initial));
}

enum _Step { address, checking, setup, pair }

class _ConnectDialog extends StatefulWidget {
  const _ConnectDialog({this.initialAddress});

  /// Checked as soon as the dialog opens; null starts by asking for the address
  final String? initialAddress;

  @override
  State<_ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<_ConnectDialog> {
  final _address = TextEditingController();
  final _code = TextEditingController();
  final _key = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _focus = FocusNode();

  _Step _step = _Step.address;
  bool _busy = false;
  bool _authRequired = true;

  // The checked and normalized server address
  String _server = '';

  @override
  void initState() {
    super.initState();
    _address.text = widget.initialAddress ?? '';
    if (widget.initialAddress != null) {
      _step = _Step.checking;
      WidgetsBinding.instance.addPostFrameCallback((_) => _check());
    }
  }

  @override
  void dispose() {
    for (final c in [_address, _code, _key, _username, _password, _confirm]) {
      c.dispose();
    }
    _focus.dispose();
    super.dispose();
  }

  AppState get _state => context.read<AppState>();

  // Ask the server what it needs and move on to that step
  Future<void> _check() async {
    setState(() => _step = _Step.checking);
    final info = await _state.probeServer(_address.text);
    if (!mounted) return;
    if (info.error != null) {
      utils.showSnackBarFailure(context, info.error!);
      if (kIsWeb) {
        Navigator.pop(context);
      } else {
        setState(() => _step = _Step.address);
      }
      return;
    }
    _server = info.address;
    _authRequired = info.authRequired;
    if (info.setupRequired) {
      setState(() => _step = _Step.setup);
    } else if (info.authRequired || _state.isCurrentServer(_server)) {
      setState(() => _step = _Step.pair);
    } else {
      await _run(() => _state.connect(_server, ''), () => 'Connected to $_server');
    }
  }

  // Run a connect or setup call, closing with the success message or showing its error
  Future<void> _run(Future<String?> Function() action, String Function() success) async {
    setState(() => _busy = true);
    final error = await action();
    if (!mounted) return;
    setState(() => _busy = false);
    if (error != null) {
      utils.showSnackBarFailure(context, error);
      if (_step == _Step.checking) setState(() => _step = _Step.address);
      return;
    }
    Navigator.pop(context);
    utils.showSnackBarSuccess(context, success());
  }

  String _pairedMessage() =>
    _state.isPaired ? 'Paired as ${_state.deviceName}' : 'Connected to ${_state.apiAddress}';

  Future<void> _submit() async {
    if (_busy) return;
    switch (_step) {
      case _Step.address:
        if (_address.text.trim().isEmpty) {
          utils.showSnackBarFailure(context, 'Enter the server address');
          return;
        }
        await _check();
      case _Step.setup:
        final failure = _key.text.trim().isEmpty ? 'Enter the setup key from the server log'
          : _username.text.trim().isEmpty ? 'Enter a username for the admin account'
          : _password.text.isEmpty ? 'Enter a password for the admin account'
          : _password.text != _confirm.text ? 'Passwords do not match'
          : null;
        if (failure != null) {
          utils.showSnackBarFailure(context, failure);
          return;
        }
        await _run(() => _state.setupServer(_server, _key.text, _username.text, _password.text),
          () => 'Set up with admin ${_username.text.trim()}');
      case _Step.pair:
        if (_code.text.trim().isEmpty && _authRequired) {
          utils.showSnackBarFailure(context, 'Enter a pairing code');
          return;
        }
        await _run(() => _state.connect(_server, _code.text), _pairedMessage);
      case _Step.checking:
        return;
    }
  }

  // Scan the setup key's QR code from the server log; the username and password still follow
  Future<void> _scanSetupKey() async {
    final key = await scanSetupQr(context);
    if (key == null || !mounted) return;
    setState(() => _key.text = key);
    utils.showSnackBarSuccess(context, 'Setup key scanned, now create the admin account');
  }

  // Scan a pairing QR code, which carries both the server address and the code. A code for
  // another server than the one being paired with could come from anyone, and a fake server could
  // ask for the admin password, so its host is shown and connecting waits for a confirm tap.
  Future<void> _scan() async {
    final scanned = await scanPairingQr(context);
    if (scanned == null || !mounted) return;
    final address = AppState.normalizeServerAddress(scanned.$1);
    final code = scanned.$2;
    if (address != _server) {
      final host = serverHost(address);
      if (host == null) {
        utils.showSnackBarFailure(context, 'The QR code has no valid server address');
        return;
      }
      if (!await _confirmServer(address, host) || !mounted) return;
    }
    setState(() {
      _address.text = address;
      _code.text = code;
    });
    await _run(() => _state.connect(address, code), _pairedMessage);
  }

  // Ask whether to trust the server a scanned QR code points to
  Future<bool> _confirmServer(String address, String host) async {
    final textTheme = Theme.of(context).textTheme;
    final insecure = Uri.parse(address).scheme != 'https';
    final confirmed = await showDialog<bool>(context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        title: const Text('Connect to this server?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('This QR code pairs with a different server:', style: textTheme.bodyMedium),
            const SizedBox(height: 12),
            Center(child: SelectableText(host, textAlign: TextAlign.center,
              style: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold))),
            Center(child: Text(address, textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(color: Colors.black54))),
            if (insecure) ...[
              const SizedBox(height: 12),
              Row(children: [
                const Icon(Icons.warning_amber, color: Colors.orange),
                const SizedBox(width: 8),
                Expanded(child: Text('Not encrypted: anyone on the network can read and change '
                  'what is sent', style: textTheme.bodySmall)),
              ]),
            ],
            const SizedBox(height: 12),
            Text('Only connect if this is your OneUp server. A fake server could ask for your '
              'admin password.', style: textTheme.bodyMedium),
          ],
        ),
        actions: [
          TextButton(
            style: ButtonStyle(foregroundColor: WidgetStateProperty.all(Colors.black)),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            style: ButtonStyle(
              backgroundColor: WidgetStateProperty.all(Colors.green),
              foregroundColor: WidgetStateProperty.all(Colors.white),
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Connect'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Widget _field(TextEditingController controller, String label, {String? hint, String? helper,
    bool obscure = false, bool autofocus = false})
  {
    return Padding(
      padding: const EdgeInsets.only(bottom: 15),
      child: TextField(
        controller: controller,
        autofocus: autofocus,
        obscureText: obscure,
        enabled: !_busy,
        decoration: InputDecoration(
          labelText: label,
          floatingLabelBehavior: FloatingLabelBehavior.always,
          labelStyle: const TextStyle(color: Colors.black),
          hintStyle: const TextStyle(color: Colors.black45),
          hintText: hint ?? label,
          helperText: helper,
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (_) => _submit(),
      ),
    );
  }

  Widget _note(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 15),
    child: Text(text, textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Colors.black54)),
  );

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final canScan = canScanQr && (_step == _Step.setup || _step == _Step.pair);
    final canGoBack = !kIsWeb && (_step == _Step.setup || _step == _Step.pair);

    final (title, children, action) = switch (_step) {
      _Step.address => ('Connect to Server', [
        _field(_address, 'Server Address', hint: 'https://oneup.example.com', autofocus: true),
      ], 'Next'),
      _Step.checking => ('Connect to Server', [
        const Padding(padding: EdgeInsets.all(15), child: CircularProgressIndicator()),
        _note(kIsWeb ? 'Checking the server...' : 'Checking ${_address.text.trim()}...'),
      ], null),
      _Step.setup => ('Set Up Server', [
        _note('Enter the setup key from the server log'),
        _field(_key, 'Setup Key', hint: 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX', autofocus: true),
        _field(_username, 'Admin Username', hint: 'At least 5 letters, digits, _ or -'),
        _field(_password, 'Password', hint: 'At least 8 characters', obscure: true),
        _field(_confirm, 'Confirm Password', obscure: true),
      ], _busy ? 'Setting up...' : 'Set Up'),
      _Step.pair => (kIsWeb ? 'Pair This Browser' : 'Pair This Device', [
        _note('Enter a pairing code from Settings > Devices'),
        _field(_code, 'Pairing Code', hint: 'XXXX-XXXX', autofocus: true,
          helper: _authRequired ? null : 'Optional: this server works without pairing'),
      ], _busy ? 'Pairing...' : 'Pair'),
    };

    // The scaffold lets snackbars show above the dialog; it's transparent to see through
    return BackHandler(
      onBack: canGoBack && !_busy ? () => setState(() => _step = _Step.address) : null,
      child: Scaffold(
      backgroundColor: Colors.transparent,
      body: KeyboardListener(
        focusNode: _focus,
        onKeyEvent: (event) => utils.dismissDialogOnEscapeKey(context, event),
        child: Dialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          child: SizedBox(
            width: Const.dialogWidth,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 15, 20, 15),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Title, with a back arrow on the left to change the server
                  Stack(
                    alignment: Alignment.center,
                    children: [
                      if (canGoBack)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: IconButton(
                            icon: const Icon(Icons.arrow_back),
                            tooltip: 'Change server',
                            padding: EdgeInsets.zero,
                            visualDensity: VisualDensity.compact,
                            onPressed: _busy ? null : () => setState(() => _step = _Step.address),
                          ),
                        ),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: canGoBack ? 40 : 0),
                        child: Text(title, style: textTheme.titleLarge, textAlign: TextAlign.center),
                      ),
                    ],
                  ),
                  const SizedBox(height: 15),
                  ...children,
                  Row(
                    children: [
                      if (canScan)
                        TextButton.icon(
                          icon: const Icon(Icons.qr_code_scanner),
                          label: const Text('Scan'),
                          style: ButtonStyle(foregroundColor: WidgetStateProperty.all(Colors.black)),
                          onPressed: _busy ? null : (_step == _Step.setup ? _scanSetupKey : _scan),
                        ),
                      const Spacer(),
                      TextButton(
                        style: ButtonStyle(
                          backgroundColor: WidgetStateProperty.all(Colors.red),
                          foregroundColor: WidgetStateProperty.all(Colors.white),
                        ),
                        onPressed: _busy ? null : () => Navigator.pop(context),
                        child: const Text('Cancel'),
                      ),
                      if (action != null) ...[
                        const SizedBox(width: 10),
                        TextButton(
                          style: ButtonStyle(
                            backgroundColor: WidgetStateProperty.all(Colors.green),
                            foregroundColor: WidgetStateProperty.all(Colors.white),
                          ),
                          onPressed: _busy ? null : _submit,
                          child: Text(action),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ));
  }
}
