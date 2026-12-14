# Cloud SQL GUI Plugin

A small macOS menu-bar app that runs one `cloud-sql-proxy` per database on a fixed local port.
The menu-bar icon shows how many databases are connected. Click it to switch each one on or off, or to copy its connection URL.

## Install

Requires macOS 14 or later and Cloud SQL Auth Proxy **v2**. The app runs on Apple Silicon and Intel.

```bash
brew install cloud-sql-proxy
gcloud auth application-default login
```

The login command requires the Google Cloud CLI. Run it once if you use Application Default Credentials. Other proxy installation options are in [Google's Cloud SQL Auth Proxy guide](https://docs.cloud.google.com/sql/docs/postgres/connect-auth-proxy).

### From the DMG

1. Download `CloudSQLPlugin.dmg` from the [latest release](https://github.com/tankoyarik/cloud-sql-gui-plugin/releases/latest).
2. Open the disk image, drag **Cloud SQL Plugin** to **Applications**, and open the copy in Applications.
3. If macOS shows **Apple could not verify** and you trust the release, click **Done**. Open **System Settings → Privacy & Security**, scroll to Security, and click **Open Anyway**. Confirm when prompted.

Older release DMGs contain an ad-hoc-signed app. See [Apple's Gatekeeper instructions](https://support.apple.com/en-us/102445) for the first-launch exception.

### From source

Install Xcode Command Line Tools with `xcode-select --install`, then run:

```bash
git clone https://github.com/tankoyarik/cloud-sql-gui-plugin.git
cd cloud-sql-gui-plugin
make install    # builds, copies to /Applications, launches
make dmg        # optional universal disk image at build/CloudSQLPlugin.dmg
```

The app starts with an empty connection list. To start it automatically, turn on **Launch at login** in Manage.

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
-c "/path/to/team key.json" -p 5441 my-project:europe-west1:prod-db
```

Supported flags are `-p/--port`, `-g/--gcloud-auth`, `-i/--auto-iam-authn`, `-c/--credentials-file`, and `--private-ip`. Quote paths that contain spaces. The preview lists skipped lines and lets you set the database engine for each connection. If you leave the port out, the preview assigns a free port starting at the engine's default. A port already assigned to another connection is skipped.

### Port already in use

If a connection fails because another connection managed by this app is using its port, the row offers to stop that named connection and retry.

If a `cloud-sql-proxy` you started elsewhere (for example in Terminal) serves a connection's own instance on its port, the row shows **Proxy running outside the app** with its PID. Switching it off asks for confirmation (instance, port, PID), then re-checks all three before stopping it. A proxy for another instance, or one whose instance can't be identified, is shown as **Port in use** and is never stopped by the app. External proxies aren't affected by **Disconnect all**. The app re-checks every 10 seconds, when the menu opens and after a busy-port error, and clears that error once the port is free.

## Where data lives

| What | Where |
|---|---|
| Connection list | `~/Library/Application Support/CloudSQLPlugin/connections.json` |
| Database passwords | login Keychain, service `CloudSQLPlugin`, one item per connection |

Review `connections.json` before sharing. It can include Google Cloud project and instance names, database usernames, and local key-file paths. Passwords are stored separately in Keychain. Keep personal configs and service-account keys outside the repository or in its ignored `local/` directory. Missing keys fall back to defaults, so a minimal row like `{"name":"staging","instance":"p:r:i","port":15432}` is enough.

After a rebuild, macOS may ask once to let the app read its Keychain items again, because the ad-hoc signature changes with each build.

## Develop

GitHub Actions runs the regression tests and verifies the universal app build on macOS.

```bash
make test   # check URLs, config loading, and proxy behavior using a local fake proxy
make app    # builds build/Cloud SQL Plugin.app
make release  # Developer ID signing + Apple notarization of build/CloudSQLPlugin.dmg
```

Or run `./create-dmg.sh`, which asks for **Dev** (ad-hoc signed, fast) or **Production** (signed, notarized and stapled); `./create-dmg.sh dev` / `./create-dmg.sh prod` skip the question.

`make release` needs a Developer ID Application certificate in your keychain and a one-time notarytool profile. See [Apple’s notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

```bash
xcrun notarytool store-credentials cloudsqlproxy-gui-app --apple-id <your Apple ID> --team-id <team id>
```

Code: `Sources/CloudSQLPlugin/Model.swift` (config, Keychain, proxy processes) and `App.swift` (UI).

## License

MIT, see [LICENSE](LICENSE).
