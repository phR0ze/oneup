import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../const.dart';
import '../../model/api_action.dart';
import '../../model/category.dart';
import '../../providers/appstate.dart';
import '../../utils/utils.dart';
import '../widgets/action_widget.dart' as widget;
import '../widgets/back_handler.dart';
import '../widgets/user_tile.dart';
import 'points.dart';
import '../../model/user.dart';
import '../../model/points.dart' as model;

/// Track which view is currently being displayed
enum Range {
  today,
  week,

  /// The 'prior' menu item; falls back to the previous week if displayed directly. Normally the
  /// prior picker resolves it to customDay or customWeek.
  prior,

  /// A single prior day given by selectedDate
  customDay,

  /// The whole Monday–Sunday week containing selectedDate
  customWeek,
}

/// Displays the points for each user in the selected window of time. This view is responsible for
/// displaying the users in the order of their points, and for displaying the points for each user
/// in the order of their actions i.e. a leader board.
class RangeView extends StatelessWidget {
  const RangeView({
    super.key,
    required this.range,
    this.selectedDate,
  });

  /// The range of time to display points for
  final Range range;

  /// For Range.customDay: the day to display. For Range.customWeek: any date within the week
  final DateTime? selectedDate;

  @override
  Widget build(BuildContext context) {
    var state = context.watch<AppState>();
    final screenWidth = MediaQuery.of(context).size.width;
    final mobile = utils.isMobile(screenWidth);

    // On mobile, right padding lives here (not in layout.dart) so the ListView
    // widget itself reaches the screen edge and the scrollbar appears there.
    final mobileRightPad = mobile ? 19.0 : 0.0;

    // Non-today ranges go back to today, the same as Escape; back on today leaves the app
    void Function()? onBack = range == Range.today
      ? null : () => state.setCurrentView(const RangeView(range: Range.today));

    return BackHandler(onBack: onBack, child: Focus(
      autofocus: true,
      onKeyEvent: (_, event) => utils.onEscapeKey(context, event, onBack),
      child: FutureBuilder<List<dynamic>>(
        future: Future.wait([
          state.getUsersWithoutAdminRole(context),
          state.getActions(context),
          state.getCategories(context),
        ]),
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }

          // Get the date range based on the selected range
          var now = DateTime.now();
          (DateTime, DateTime)? dateRange;
          switch (range) {
            case Range.today:
              dateRange = (
                DateTime(now.year, now.month, now.day),
                DateTime(now.year, now.month, now.day, 23, 59, 59)
              );
            case Range.week:
              var weekStart = now.subtract(Duration(days: now.weekday - 1));
              dateRange = (
                DateTime(weekStart.year, weekStart.month, weekStart.day),
                DateTime(now.year, now.month, now.day, 23, 59, 59)
              );
            case Range.prior:
              var weekStart = now.subtract(Duration(days: now.weekday - 1));
              var priorWeekStart = weekStart.subtract(const Duration(days: 7));
              dateRange = (
                DateTime(priorWeekStart.year, priorWeekStart.month, priorWeekStart.day),
                DateTime(weekStart.year, weekStart.month, weekStart.day).subtract(const Duration(seconds: 1))
              );
            case Range.customDay:
              if (selectedDate != null) {
                var d = selectedDate!;
                dateRange = (
                  DateTime(d.year, d.month, d.day),
                  DateTime(d.year, d.month, d.day, 23, 59, 59),
                );
              }
            case Range.customWeek:
              if (selectedDate != null) {
                var ws = selectedDate!.subtract(Duration(days: selectedDate!.weekday - 1));
                dateRange = (
                  DateTime(ws.year, ws.month, ws.day),
                  DateTime(ws.year, ws.month, ws.day, 23, 59, 59).add(const Duration(days: 6)),
                );
              }
          }

          // Now that we have all users and actions
          var users = snapshot.data![0] as List<User>;
          var actions = snapshot.data![1] as List<ApiAction>;
          var categories = snapshot.data![2] as List<Category>;

          // Get the points for each user within the given date range
          return FutureBuilder<List<List<model.Points>>>(
            future: Future.wait(users.map((u) => state.getPoints(context, u.id, null, dateRange))),
            builder: (context, pointsSnapshot) {
              if (!pointsSnapshot.hasData) {
                return const Center(child: CircularProgressIndicator());
              }

              // Now sort the users by the sum of their points
              var sortedUsers = List.generate(users.length, (i) => (users[i], pointsSnapshot.data![i]));
              sortedUsers.sort((x, y) {
                var xPoints = x.$2.fold(0, (a, v) => a + (v).value);
                var yPoints = y.$2.fold(0, (a, v) => a + (v).value);
                return yPoints.compareTo(xPoints);
              });

              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (dateRange != null)
                    Padding(
                      padding: EdgeInsets.only(right: mobileRightPad),
                      child: Text(
                        range == Range.today || range == Range.customDay
                          ? '${_fmtDate(dateRange.$1)}, ${dateRange.$1.year}'
                          : _fmtRange(dateRange.$1, dateRange.$2, range),
                        style: Theme.of(context).textTheme.titleMedium!.copyWith(
                          color: Colors.grey[600],
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  SizedBox(height: mobile ? 7 : 12),
                  Expanded(
                    // ClipPath clips the top edge (stops content scrolling over the date
                    // text) while extending 50px to the left so medal icons can still
                    // overflow into the layout padding without being cut off.
                    child: ClipPath(
                      clipper: const _MedalOverflowClipper(),
                      child: ListView.builder(
                        clipBehavior: Clip.none,
                        padding: EdgeInsets.only(top: mobile ? 17 : 22, right: mobileRightPad),
                        itemCount: sortedUsers.length,
                        itemBuilder: (_, index) {
                  var (user, points) = sortedUsers[index];

                  // Group points by action and sign, summing each group, so an action with
                  // both positive and negative points shows two pills rather than a net value
                  var groupedPoints = <(String, bool), int>{};
                  for (var point in points) {
                    var actionDesc = actions.firstWhere((a) => a.id == point.actionId).desc;
                    var key = (actionDesc, point.value < 0);
                    groupedPoints[key] = (groupedPoints[key] ?? 0) + point.value;
                  }

                  // Sort by action description (case-insensitive), positive pill before negative
                  var sortedGroupedPoints = groupedPoints.entries.toList()
                    ..sort((a, b) {
                      var byDesc = a.key.$1.toLowerCase().compareTo(b.key.$1.toLowerCase());
                      if (byDesc != 0) return byDesc;
                      return (a.key.$2 ? 1 : 0).compareTo(b.key.$2 ? 1 : 0);
                    });

                  // Also calculate the sum of positive and negative points for the user
                  var pos_total = points.where((x) => (x).value > 0).fold(0, (a, v) => a + (v).value);
                  var neg_total = points.where((x) => (x).value < 0).fold(0, (a, v) => a + (v).value);
              
                  final userTile = UserTile(
                    user: user.username,
                    order: points.isNotEmpty && index < 3 ? index : -1,
                    pos: pos_total, neg: neg_total,
                    mobile: mobile,
                    onTap: () {
                      state.setCurrentView(PointsView(
                        user: user,
                        actions: actions.where((a) => a.approved).toList(),
                        categories: categories));
                    }
                  );

                  final actionChips = groupedPoints.isNotEmpty
                    ? Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        direction: Axis.horizontal,
                        children: sortedGroupedPoints.map((entry) =>
                          widget.ActionWidget(
                            key: ValueKey(entry.key),
                            desc: entry.key.$1, points: entry.value, mobile: mobile)
                        ).toList(),
                      )
                    : null;

                  return Padding(
                    padding: const EdgeInsets.only(bottom: Const.userTileSpacing),
                    child: mobile
                      // Mobile: stacked layout, no brace, chips below tile
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            userTile,
                            if (actionChips != null)
                              Padding(
                                padding: const EdgeInsets.only(top: 8),
                                child: actionChips,
                              ),
                          ],
                        )
                      // Desktop: side-by-side with brace
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(0, 0, 20, 0),
                              child: SizedBox(width: 330, child: userTile),
                            ),
                            if (actionChips != null)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(0, 6, 6, 0),
                                child: Image.asset(Const.assetCurlyBraceImage),
                              ),
                            if (actionChips != null)
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: actionChips,
                                ),
                              ),
                          ],
                        ),
                  );
                },
                      ),
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    ));
  }
}

// Clips the ListView at its top edge to prevent items scrolling over the date
// text, while extending 50px left so medal icons can overflow into the layout
// padding without being cut off.
class _MedalOverflowClipper extends CustomClipper<Path> {
  const _MedalOverflowClipper();

  @override
  Path getClip(Size size) => Path()
    ..moveTo(-50, 0)
    ..lineTo(size.width, 0)
    ..lineTo(size.width, size.height)
    ..lineTo(-50, size.height)
    ..close();

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}

String _monthAbbr(int m) => const [
  '', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
][m];

String _fmtDate(DateTime d) => '${_monthAbbr(d.month)} ${d.day}';

String _fmtRange(DateTime start, DateTime end, Range _) =>
  '${_fmtDate(start)} – ${_fmtDate(end)}, ${start.year}';
