DROP TRIGGER IF EXISTS protect_builtin_role_delete;
DROP TRIGGER IF EXISTS protect_builtin_role_update;
ALTER TABLE role DROP COLUMN builtin;
