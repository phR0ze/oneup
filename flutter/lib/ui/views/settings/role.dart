import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../providers/appstate.dart';
import '../../../utils/utils.dart';
import '../../widgets/section.dart';
import '../../widgets/input.dart';
import 'settings.dart';

class RoleView extends StatelessWidget {
  const RoleView({super.key});

  @override
  Widget build(BuildContext context) {
    var state = context.watch<AppState>();
    final mobile = utils.isMobile(MediaQuery.of(context).size.width);
    var textStyle = Theme.of(context).textTheme.headlineSmall?.copyWith(fontSize: mobile ? 18 : null);

    return FutureBuilder(
      future: state.getRoles(context),
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        var roles = snapshot.data!;

        return Section(title: 'Roles',
          onEnterKey: () => _showAddRoleDialog(context, state),
          onEscapeKey: () => state.setCurrentView(const SettingsView()),
          child: ScrollbarTheme(
            data: ScrollbarThemeData(
              thumbVisibility: WidgetStateProperty.all(true),
              trackVisibility: WidgetStateProperty.all(true),
            ),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: roles.length,
              itemBuilder: (_, index) {
                var role = roles[index];
                return ListTile(
                  leading: const Icon(size: 30, Icons.badge),
                  title: Text(role.name, style: textStyle),
                  subtitle: Text('Id: ${role.id},  ${role.builtin ? 'Built-in,  ' : ''}Created: ${role.createdAt.toLocal().toString()},  Updated: ${role.updatedAt.toLocal().toString()}'),

                  // Built-in roles can't be renamed or deleted
                  onTap: role.builtin ? null : () => showDialog<String>(context: context,
                    builder: (dialogContext) => InputView(
                      title: 'Edit Role',
                      inputLabel: 'Role Name',
                      buttonName: 'Save',
                      initialValue: role.name,
                      onSubmit: (val, [String? val2, int? val3, bool? val4]) async {
                        await state.updateRole(dialogContext, role.id, val.trim());
                      },
                    ),
                  ),
                  trailing: role.builtin ? const Icon(Icons.lock) : IconButton(
                    icon: const Icon(Icons.delete, color: Colors.red),
                    onPressed: () async {
                      await state.removeRole(context, role.id);
                    },
                  ),
                );
              },
            ),
          ),
          trailing: Padding(
            padding: const EdgeInsets.all(10),
            child: TextButton(
              child: Text('Add Role', style: TextStyle(fontSize: mobile ? 14 : 18)),
              style: ButtonStyle(
                backgroundColor: WidgetStateProperty.all(Colors.green),
                foregroundColor: WidgetStateProperty.all(Colors.white),
              ),
              onPressed: () => _showAddRoleDialog(context, state),
            ),
          ),
        );
      },
    );
  }
}

/// Show a dialog to create a new role
void _showAddRoleDialog(BuildContext context, AppState state) {
  showDialog<String>(context: context,
    builder: (dialogContext) => InputView(
      title: 'Create a new role',
      inputLabel: 'Name',
      buttonName: 'Save',
      onSubmit: (val, [String? val2, int? val3, bool? val4]) async {
        await state.addRole(dialogContext, val.trim());
      },
    ),
  );
} 