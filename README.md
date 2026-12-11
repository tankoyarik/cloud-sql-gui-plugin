# Cloud SQL GUI Plugin

A small macOS menu-bar app that runs one `cloud-sql-proxy` per database on a fixed local port.
The menu-bar icon shows how many databases are connected. Click it to switch each one on or off, or to copy its connection URL.

## Install

Requirements: macOS 14+ and the proxy (building from source also needs `xcode-select --install`):

```bash
gcloud components install cloud-sql-proxy   # or: brew install cloud-sql-proxy
gcloud auth application-default login       # unless you use the "-g" toggle or a key file
```

The app starts with no connections; you add your own.

**One-line install** (recommended). It downloads the latest release with `curl`, so macOS doesn't show the "Apple could not verify…" prompt:

```bash
curl -fsSL https://raw.githubusercontent.com/tankoyarik/cloud-sql-gui-plugin/main/install.sh | sh
```

Run the same command again to update.

**From the DMG:** download `CloudSQLPlugin.dmg` from the [latest release](https://github.com/tankoyarik/cloud-sql-gui-plugin/releases/latest), open it and drag the app to Applications. The app isn't notarized, so a browser download shows *"Cloud SQL Plugin" Not Opened*. Click **Done**, then either run:

```bash
xattr -dr com.apple.quarantine "/Applications/Cloud SQL Plugin.app"
```

or open **System Settings → Privacy & Security** and click **Open Anyway**. (On macOS 15 and later, right-click → Open no longer skips this prompt.)

**From source:**

```bash
make install    # builds, copies to /Applications, launches
make dmg        # builds build/CloudSQLPlugin.dmg (universal: Apple Silicon + Intel)
```

Building from source avoids the warning. Turn on **Launch at login** in Manage….

## Use

Open **Manage… → +** and fill in:

- **Instance**: `project:region:instance` (`gcloud sql instances list --format="value(connectionName)"`)
- **Local port**: what your client connects to on `127.0.0.1`
- **Credential source**: choose Application Default Credentials, gcloud CLI login, or a service-account key file
- **IAM database login**: available for PostgreSQL and MySQL with Application Default Credentials or a key file
- **User / Password / Database**: only used to build the copied connection URL. The proxy doesn't need them.

### Import from a text file

**Manage… → Import…** reads one connection per line, written as a `cloud-sql-proxy` command (the leading `cloud-sql-proxy` is optional). Blank lines and `#` comments are ignored:

```
# name is taken from the instance part
cloud-sql-proxy -g -p 5439 my-project:us-central1:dev-db
cloud-sql-proxy --auto-iam-authn -p 54329 my-project:europe-west1:analytics
-c /path/to/key.json -p 5441 my-project:europe-west1:prod-db
```

Understood flags: `-p/--port`, `-g/--gcloud-auth`, `-i/--auto-iam-authn`, `-c/--credentials-file`, `--private-ip`. Connections that already exist (same instance and port) are skipped; a line without a port gets the next free one.

### Port already in use

If a connection fails because its port is busy, its row offers **Stop the other proxy and connect**. It only stops a `cloud-sql-proxy` (for example one left running in a terminal) and never touches other programs.

## Where data lives

| What | Where |
|---|---|
| Connection list (no secrets) | `~/Library/Application Support/CloudSQLPlugin/connections.json` |
| Database passwords | login Keychain, service `CloudSQLPlugin`, one item per connection |

To share a setup with a colleague, send them `connections.json` (it holds no passwords). Missing keys fall back to defaults, so a minimal row like `{"name":"staging","instance":"p:r:i","port":15432}` is enough.

After a rebuild, macOS may ask once to let the app read its Keychain items again, because the ad-hoc signature changes with each build.

## Develop

```bash
make test   # check URLs, config loading, and proxy behavior using a local fake proxy
make app    # builds build/Cloud SQL Plugin.app
make release  # Developer ID signing + Apple notarization of build/CloudSQLPlugin.dmg
```

`make release` needs a "Developer ID Application" certificate in your keychain and a one-time notarytool profile:

```bash
xcrun notarytool store-credentials cloudsql-notary --apple-id <your Apple ID> --team-id <team id>
```

Code: `Sources/CloudSQLPlugin/Model.swift` (config, Keychain, proxy processes) and `App.swift` (UI).

## License

MIT, see [LICENSE](LICENSE).
