-- Built-in roles grant built-in permissions by name, so they can't be renamed or deleted
ALTER TABLE role ADD COLUMN builtin BOOLEAN NOT NULL DEFAULT 0;
UPDATE role SET builtin = 1 WHERE name = 'admin';
INSERT INTO role (name, builtin) SELECT 'admin', 1 WHERE NOT EXISTS (SELECT 1 FROM role WHERE name = 'admin');

-- Enforce it in the database too, so no code path can change a built-in role or mark a role built-in
CREATE TRIGGER protect_builtin_role_update BEFORE UPDATE OF name, builtin ON role
WHEN OLD.builtin OR NEW.builtin <> OLD.builtin BEGIN
  SELECT RAISE(ABORT, 'Built-in roles cannot be changed');
END;

CREATE TRIGGER protect_builtin_role_delete BEFORE DELETE ON role WHEN OLD.builtin BEGIN
  SELECT RAISE(ABORT, 'Built-in roles cannot be deleted');
END;
