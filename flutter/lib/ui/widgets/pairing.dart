import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../../const.dart';
import '../../model/device.dart';

/// QR codes for pairing carry the server address and the one-time code as
/// `oneup://pair?server=<address>&code=<code>`
String pairingUri(String server, String code) =>
  Uri(scheme: 'oneup', host: 'pair', queryParameters: {'server': server, 'code': code}).toString();

/// Read the server address and code back out of a pairing QR code
(String, String)? parsePairingUri(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme != 'oneup' || uri.host != 'pair') return null;
  final server = uri.queryParameters['server'];
  final code = uri.queryParameters['code'];
  if (server == null || server.isEmpty || code == null || code.isEmpty) return null;
  return (server, code);
}

/// Whether this platform can scan QR codes with a camera
bool get canScanQr => !kIsWeb
  && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

/// Open the camera to scan a pairing QR code, returning its server address and code
Future<(String, String)?> scanPairingQr(BuildContext context) {
  return Navigator.of(context).push<(String, String)>(
    MaterialPageRoute(fullscreenDialog: true, builder: (_) => const _QrScanView()));
}

class _QrScanView extends StatefulWidget {
  const _QrScanView();

  @override
  State<_QrScanView> createState() => _QrScanViewState();
}

class _QrScanViewState extends State<_QrScanView> {
  final _controller = MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  bool _done = false;
  String? _message;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final barcode in capture.barcodes) {
      final pairing = parsePairingUri(barcode.rawValue ?? '');
      if (pairing != null) {
        _done = true;
        Navigator.of(context).pop(pairing);
        return;
      }
    }
    setState(() => _message = 'Not a OneUp pairing code');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Scan Pairing Code'),
      ),
      body: Stack(
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error) => Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  error.errorCode == MobileScannerErrorCode.permissionDenied
                    ? 'Camera access is needed to scan the code. Allow it in the system settings, or type the code instead.'
                    : 'Camera unavailable: ${error.errorDetails?.message ?? error.errorCode.name}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 16),
                ),
              ),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _message ?? 'Point the camera at the QR code shown under Settings > Devices',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 16),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Show a new pairing code as a QR code and text, with a countdown until it expires
Future<void> showPairingCodeDialog(BuildContext context, String server, PairingCode code) {
  return showDialog<void>(context: context,
    builder: (_) => _PairingCodeDialog(server: server, code: code));
}

class _PairingCodeDialog extends StatefulWidget {
  const _PairingCodeDialog({required this.server, required this.code});

  final String server;
  final PairingCode code;

  @override
  State<_PairingCodeDialog> createState() => _PairingCodeDialogState();
}

class _PairingCodeDialogState extends State<_PairingCodeDialog> {
  late final DateTime _expiresAt;
  late final Timer _timer;
  Duration _left = Duration.zero;

  @override
  void initState() {
    super.initState();
    _expiresAt = DateTime.now().add(Duration(seconds: widget.code.expiresIn));
    _tick();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  void _tick() {
    final left = _expiresAt.difference(DateTime.now());
    setState(() => _left = left.isNegative ? Duration.zero : left);
    if (left.isNegative) _timer.cancel();
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final expired = _left == Duration.zero;
    final minutes = _left.inMinutes;
    final seconds = (_left.inSeconds % 60).toString().padLeft(2, '0');

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: SizedBox(
        width: Const.dialogWidth,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 15, 20, 15),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Pair ${widget.code.name}', style: textTheme.titleLarge),
              const SizedBox(height: 15),
              Opacity(
                opacity: expired ? 0.15 : 1,
                child: QrImageView(
                  data: pairingUri(widget.server, widget.code.code),
                  size: 220,
                  backgroundColor: Colors.white,
                ),
              ),
              const SizedBox(height: 10),
              SelectableText(widget.code.code,
                style: textTheme.headlineMedium?.copyWith(
                  fontFamily: 'monospace', letterSpacing: 4, fontWeight: FontWeight.w600,
                  color: expired ? Colors.black26 : Colors.black)),
              const SizedBox(height: 10),
              Text(
                expired
                  ? 'This code expired, create a new one'
                  : 'Scan with the app or enter the code during setup. Expires in $minutes:$seconds',
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(color: expired ? Colors.red : Colors.black54),
              ),
              const SizedBox(height: 15),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    child: const Text('Copy Code'),
                    style: ButtonStyle(foregroundColor: WidgetStateProperty.all(Colors.black)),
                    onPressed: expired ? null
                      : () => Clipboard.setData(ClipboardData(text: widget.code.code)),
                  ),
                  const SizedBox(width: 5),
                  TextButton(
                    child: const Text('Done'),
                    style: ButtonStyle(
                      backgroundColor: WidgetStateProperty.all(Colors.green),
                      foregroundColor: WidgetStateProperty.all(Colors.white),
                    ),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
