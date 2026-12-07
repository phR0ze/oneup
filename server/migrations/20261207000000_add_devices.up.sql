-- Paired devices; every device has the contributor level and deleting the row revokes it
CREATE TABLE IF NOT EXISTS device (
  id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
  name VARCHAR(255) NOT NULL,
  last_seen_at TIMESTAMP DATETIME,
  created_at TIMESTAMP DATETIME DEFAULT(datetime('subsec')),
  updated_at TIMESTAMP DATETIME DEFAULT(datetime('subsec'))
);

-- Create trigger to update the updated_at field on device rename
CREATE TRIGGER update_device AFTER UPDATE OF name ON device BEGIN
  UPDATE device SET updated_at = CURRENT_TIMESTAMP WHERE id=NEW.id;
END;

-- Device tokens, rotated on every use; only SHA-384 hashes are stored. The newest row is the
-- device's current token; older rows are kept so that reusing one can be detected.
CREATE TABLE IF NOT EXISTS device_token (
  id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
  device_id INTEGER NOT NULL REFERENCES device(id) ON DELETE CASCADE,
  token_hash VARCHAR(255) NOT NULL UNIQUE,
  used_at TIMESTAMP DATETIME,
  created_at TIMESTAMP DATETIME DEFAULT(datetime('subsec'))
);
CREATE INDEX IF NOT EXISTS device_token_device_id ON device_token(device_id);

-- One-time pairing codes created by an admin; only the SHA-384 hash of the code is stored
CREATE TABLE IF NOT EXISTS pairing_code (
  id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
  code_hash VARCHAR(255) NOT NULL UNIQUE,
  name VARCHAR(255) NOT NULL,
  expires_at TIMESTAMP DATETIME NOT NULL,
  used_at TIMESTAMP DATETIME,
  failed_attempts INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMP DATETIME DEFAULT(datetime('subsec'))
);
