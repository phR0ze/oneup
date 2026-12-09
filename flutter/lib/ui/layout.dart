import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../const.dart';
import '../providers/appstate.dart';
import '../utils/utils.dart';
import 'views/range.dart';
import 'views/rewards.dart';
import 'widgets/appbar.dart' as appbar;
import 'widgets/server_setup.dart';

class Layout extends StatefulWidget {
  const Layout({super.key});

  @override
  State<Layout> createState() => _LayoutState();
}

class _LayoutState extends State<Layout> {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  var _drawerOpen = false;

  @override
  Widget build(BuildContext context) {
    var state = context.watch<AppState>();
    var view = state.currentView;

    return LayoutBuilder(
      builder: (context, constraints) {
        final mobile = utils.isMobile(constraints.maxWidth);
        final hPadding = mobile ? 24.0 : utils.contentPadding(constraints) + 20;

        // Claim the back button while the drawer is open so it closes the drawer. Flutter doesn't
        // report the drawer as able to handle back, so Android's predictive back closes the app.
        return PopScope(
          canPop: !_drawerOpen,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _scaffoldKey.currentState?.closeDrawer();
          },
          child: Scaffold(
          key: _scaffoldKey,
          onDrawerChanged: (open) => setState(() => _drawerOpen = open),
          appBar: appbar.build(context, constraints, mobile),
          drawer: mobile ? appbar.buildDrawer(context) : null,
          // Keep content clear of the navigation bar and display cutouts; the app bar
          // already handles the status bar
          body: SafeArea(top: false, child: Padding(
            // RangeView manages its own right padding on mobile so the ListView
            // widget reaches the screen edge and its scrollbar appears there.
            // All other views get the normal symmetric padding.
            padding: EdgeInsets.fromLTRB(
              hPadding,
              mobile ? Const.contentPaddingTop - 10 : Const.contentPaddingTop,
              mobile && (view is RangeView || view is RewardsView) ? 0.0 : hPadding,
              0,
            ),
            // Hold off on views (and their API calls) until the server address is known
            child: switch (state.serverStatus) {
              ServerStatus.loading => const Center(child: CircularProgressIndicator()),
              ServerStatus.unconfigured || ServerStatus.setup => const ServerSetupPrompt(),
              ServerStatus.ready => view,
            },
          )),
        ));
      }
    );
  }
}
