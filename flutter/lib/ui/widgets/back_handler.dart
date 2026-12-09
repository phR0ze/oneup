import 'package:flutter/material.dart';

/// Routes the system back button/gesture to [onBack], the same handler as the view's back arrow,
/// instead of letting it pop the app's only route and close the app. With a null [onBack] the
/// back button behaves normally.
class BackHandler extends StatelessWidget {
  const BackHandler({super.key, required this.onBack, required this.child});

  final Function()? onBack;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: onBack == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;

        // Blocking the pop also stops it from closing an open drawer, so close that first
        final scaffold = Scaffold.maybeOf(context);
        if (scaffold != null && scaffold.isDrawerOpen) {
          scaffold.closeDrawer();
          return;
        }
        onBack?.call();
      },
      child: child,
    );
  }
}
