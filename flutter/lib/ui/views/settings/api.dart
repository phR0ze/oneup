import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:oneup/ui/views/settings/settings.dart';
import '../../../providers/appstate.dart';
import '../../../utils/utils.dart';
import '../../widgets/section.dart';
import '../../widgets/server_setup.dart';

enum _fields {
  address,
}

class ServerView extends StatefulWidget {
  const ServerView({super.key});

  @override
  State<ServerView> createState() => _ServerViewState();
}

class _ServerViewState extends State<ServerView> {
  Map<_fields, TextEditingController> controllers = {};

  @override
  void initState() {
    super.initState();
  }

  @override
  void dispose() {
    controllers.forEach((key, value) {
      value.dispose();
    });
    controllers.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    var state = context.watch<AppState>();
    final mobile = utils.isMobile(MediaQuery.of(context).size.width);
    var labelStyle = TextStyle(color: Colors.black38, fontSize: mobile ? 14 : 18);
    var floatingLabelStyle = TextStyle(color: Colors.black, fontSize: mobile ? 15 : 20);

    // Dynamically create controllers as needed
    for (var key in _fields.values) {
      if (!controllers.containsKey(key)) {
        controllers[key] = TextEditingController();
      }
      if (key == _fields.address && controllers[key]!.text.isEmpty) {
        controllers[key]!.text = state.apiAddress;
      }
    }

    return Section(title: 'API',
      onEscapeKey: () => {
        state.setCurrentView(const SettingsView())
      },
      child: Padding(
        padding: const EdgeInsets.all(30),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              maxLength: 128,
              controller: controllers[_fields.address],
              decoration: InputDecoration(
                floatingLabelStyle: floatingLabelStyle,
                floatingLabelBehavior: FloatingLabelBehavior.always,
                labelText: 'Server address',
                labelStyle: labelStyle,
                hintStyle: labelStyle,
                hintText: 'Enter the DNS name or IP address of the server',
                border: const OutlineInputBorder(),
              ),
            ),
            Text('Switching servers pairs this device again, so have a pairing code ready',
              style: TextStyle(color: Colors.black54, fontSize: mobile ? 13 : 16)),
          ],
        ),
      ),
      trailing: Padding(
        padding: const EdgeInsets.all(10),
        child: TextButton(
          child: Text('Save', style: TextStyle(fontSize: mobile ? 14 : 18)),
          style: ButtonStyle(
            backgroundColor: WidgetStateProperty.all(Colors.green),
            foregroundColor: WidgetStateProperty.all(Colors.white),
          ),
          onPressed: () {
            updateApiAddress(context, state, controllers[_fields.address]!.text.trim());
          },
        ),
      ),
    );
  }
}

/// Switch to another server, which needs this device paired with it
void updateApiAddress(BuildContext context, AppState state, String address) {
  address = AppState.normalizeServerAddress(address);
  if (address.isEmpty) {
    utils.showSnackBarFailure(context, 'Server address cannot be empty');
    return;
  }
  if (address == state.apiAddress) {
    utils.showSnackBarSuccess(context, 'Server address unchanged');
    return;
  }
  showServerSetupDialog(context, address: address);
}
