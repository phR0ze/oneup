//! Command line
//!
//! - With no arguments the binary runs the server, so the container's command stays `/app/oneup`
//! - Subcommands are admin tasks run on the server host against the server's own database, e.g.
//!   `podman exec <container> /app/oneup pair` to pair a device when none is left to do it from

use anyhow::{anyhow, bail, Result};
use sqlx::{migrate::MigrateDatabase, sqlite::Sqlite, SqlitePool};

use crate::{db, model, state};

/// Name a device paired from the command line gets unless `--name` is given
const DEFAULT_DEVICE_NAME: &str = "New device";

/// Command line usage
pub(crate) const USAGE: &str = "\
Usage: oneup [command]

Commands:
  (none)    Run the server
  pair      Print a one-time pairing code for a new device, valid for 10 minutes
              --name <name>       Name the paired device gets (default: \"New device\")
              --server <address>  Address the app connects to, e.g. https://oneup.example.com;
                                  also prints a QR code carrying it and the code for the app
  version   Print the version
  help      Show this help

The server's own environment (DATABASE_URL etc.) selects the database, so run commands where the
server runs, e.g. `podman exec <container> /app/oneup pair --name Laptop`.
";

/// What the command line asks for
#[derive(Debug, PartialEq)]
pub(crate) enum Command {
  Serve,
  Pair { name: String, server: Option<String> },
  Version,
  Help,
}

/// Parse the command line arguments, without the program name
pub(crate) fn parse<I: IntoIterator<Item = String>>(args: I) -> Result<Command>
{
  let mut args = args.into_iter();
  match args.next().as_deref() {
    None => Ok(Command::Serve),
    Some("help" | "-h" | "--help") => Ok(Command::Help),
    Some("version" | "-V" | "--version") => Ok(Command::Version),
    Some("pair") => {
      let (mut name, mut server) = (None, None);
      while let Some(arg) = args.next() {
        if matches!(arg.as_str(), "-h" | "--help") {
          return Ok(Command::Help);
        }

        // Options take their value as the next argument or after `=`
        let (flag, inline) = match arg.split_once('=') {
          Some((flag, value)) => (flag.to_string(), Some(value.to_string())),
          None => (arg.clone(), None),
        };
        if !matches!(flag.as_str(), "--name" | "--server") {
          bail!("unknown option for pair: {arg}");
        }
        let value = match inline {
          Some(value) => value,
          None => args.next().ok_or_else(|| anyhow!("{flag} needs a value"))?,
        };
        match flag.as_str() {
          "--name" => name = Some(value),
          _ => server = Some(parse_server(&value)?),
        }
      }
      Ok(Command::Pair { name: name.unwrap_or_else(|| DEFAULT_DEVICE_NAME.to_string()), server })
    }
    Some(other) => bail!("unknown command: {other}"),
  }
}

// The app connects to the address as given, so it needs the scheme and a host
fn parse_server(value: &str) -> Result<String>
{
  let value = value.trim().trim_end_matches('/');
  let host = value.strip_prefix("https://").or_else(|| value.strip_prefix("http://"));
  match host {
    Some(host) if !host.is_empty() && !host.contains(char::is_whitespace) => Ok(value.to_string()),
    _ => bail!("--server must be an http:// or https:// address, e.g. https://oneup.example.com"),
  }
}

/// Create a pairing code in the server's database and print it, with a QR code when the server
/// address is known
pub(crate) async fn pair(config: &model::Config, name: &str, server: Option<&str>) -> Result<()>
{
  // Don't create an empty database somewhere the server isn't looking
  if !Sqlite::database_exists(&config.database_url).await? {
    bail!("no database at {}: run this where the server runs, with its DATABASE_URL",
      config.database_url);
  }
  let db = state::open(&config.database_url).await?;
  let result = create_code(&db, name).await;
  db.close().await;

  for line in render(&result?, server)? {
    println!("{line}");
  }
  Ok(())
}

// Create the code, refusing on a server that hasn't been set up: its setup key pairs the first device
async fn create_code(db: &SqlitePool, name: &str) -> Result<model::PairingCode>
{
  if !db::user::any(db).await? {
    bail!("this server has no accounts yet: set it up with the setup key from the server log, \
      which also pairs the device it's entered on");
  }
  Ok(db::device::create_pairing_code(db, name).await?)
}

// The lines to print for a new pairing code
fn render(code: &model::PairingCode, server: Option<&str>) -> Result<Vec<String>>
{
  let mut lines = vec![
    format!("Pairing code for \"{}\": {}", code.name, code.code),
    format!("It works once and expires in {} minutes.", code.expires_in / 60),
  ];
  match server {
    Some(server) => {
      lines.push(format!("Scan this QR code in the app to connect to {server} and pair:"));
      lines.extend(state::terminal_qr(&pairing_uri(server, &code.code))?.into_iter().map(|l| format!("    {l}")));
      lines.push("Or type the code into the app's or browser's pairing screen.".to_string());
    }
    None => {
      lines.push("Type it into the app's or browser's pairing screen.".to_string());
      lines.push("Add --server <address> to also print a QR code the app can scan.".to_string());
    }
  }
  lines.push("The paired device still needs the admin password for admin settings.".to_string());
  Ok(lines)
}

/// Link the app reads a server address and pairing code from, matching the QR codes it shows under
/// Settings > Devices: `oneup://pair?server=<address>&code=<code>`
fn pairing_uri(server: &str, code: &str) -> String
{
  format!("oneup://pair?server={}&code={}", percent_encode(server), percent_encode(code))
}

// Percent-encode everything but the unreserved characters, as a query value
fn percent_encode(value: &str) -> String
{
  value.bytes().map(|b| match b {
    b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => (b as char).to_string(),
    _ => format!("%{b:02X}"),
  }).collect()
}

#[cfg(test)]
mod tests
{
  use super::*;

  fn args(list: &[&str]) -> Vec<String>
  {
    list.iter().map(|s| s.to_string()).collect()
  }

  fn pair_cmd(name: &str, server: Option<&str>) -> Command
  {
    Command::Pair { name: name.to_string(), server: server.map(str::to_string) }
  }

  #[test]
  fn test_parse()
  {
    assert_eq!(parse(args(&[])).unwrap(), Command::Serve);
    assert_eq!(parse(args(&["help"])).unwrap(), Command::Help);
    assert_eq!(parse(args(&["--help"])).unwrap(), Command::Help);
    assert_eq!(parse(args(&["--version"])).unwrap(), Command::Version);
    assert_eq!(parse(args(&["pair", "-h"])).unwrap(), Command::Help);
    assert_eq!(parse(args(&["pair"])).unwrap(), pair_cmd(DEFAULT_DEVICE_NAME, None));
    assert_eq!(parse(args(&["pair", "--name", "Laptop", "--server", "https://oneup.example.com/"])).unwrap(),
      pair_cmd("Laptop", Some("https://oneup.example.com")));
    assert_eq!(parse(args(&["pair", "--name=My Phone", "--server=http://192.168.1.2:8080"])).unwrap(),
      pair_cmd("My Phone", Some("http://192.168.1.2:8080")));
  }

  #[test]
  fn test_parse_errors()
  {
    assert!(parse(args(&["run"])).is_err());
    assert!(parse(args(&["pair", "--name"])).is_err());
    assert!(parse(args(&["pair", "--bogus", "x"])).is_err());
    for server in ["oneup.example.com", "ftp://oneup.example.com", "https://", "http://a b"] {
      assert!(parse(args(&["pair", "--server", server])).is_err(), "{server}");
    }
  }

  #[test]
  fn test_pairing_uri()
  {
    assert_eq!(pairing_uri("https://oneup.example.com:8443", "ABCD-1234"),
      "oneup://pair?server=https%3A%2F%2Foneup.example.com%3A8443&code=ABCD-1234");
  }

  #[test]
  fn test_render()
  {
    let code = model::PairingCode { code: "ABCD-1234".to_string(), name: "Laptop".to_string(),
      expires_in: db::device::PAIRING_CODE_TTL };
    let plain = render(&code, None).unwrap();
    assert_eq!(plain[0], "Pairing code for \"Laptop\": ABCD-1234");
    assert!(plain[1].contains("10 minutes"));

    // The QR code comes only with the server address
    let qr = render(&code, Some("https://oneup.example.com")).unwrap();
    assert!(qr.len() > plain.len() + 10);
    assert!(qr.iter().any(|l| l.contains('█')));
    assert!(!plain.iter().any(|l| l.contains('█')));
  }

  #[tokio::test]
  async fn test_create_code_pairs_a_device()
  {
    let state = state::test_auth_required().await;
    let code = create_code(state.db(), "Laptop").await.unwrap();
    let paired = db::device::pair(state.db(), &code.code).await.unwrap();
    assert_eq!(paired.device.name, "Laptop");
    assert!(paired.device_token.is_some());

    // It works once
    assert!(db::device::pair(state.db(), &code.code).await.is_err());
  }

  #[tokio::test]
  async fn test_create_code_refuses_before_setup()
  {
    let (state, _key) = state::test_new_server(model::Config::test()).await;
    let err = create_code(state.db(), "Laptop").await.unwrap_err();
    assert!(err.to_string().contains("setup key"));
  }
}
