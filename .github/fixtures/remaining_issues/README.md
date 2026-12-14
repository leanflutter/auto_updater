# Remaining issue reproductions

These fixtures investigate #53, #60, #79, and #80 with the public
`auto_updater 2.0.0` and platform implementation `1.0.0` packages. They create
fresh Flutter Release consumers, local HTTP/HTTPS endpoints, and temporary
signing keys. No reporter's private installer or feed is required.

## macOS

Requires Flutter 3.50.0, Xcode, Python 3, and OpenSSL with Ed25519 support.
Run from the repository root:

```sh
python3 .github/fixtures/remaining_issues/run_macos.py --repeat 5
```

The script prints its temporary evidence directory. Each run preserves JSON
results and process logs in a separate `runs/` subdirectory. It checks:

- Invalid public-key startup errors reach the `setFeedURL` caller.
- Immediate and one-second-delayed foreground checks before `runApp` both
  receive native update-available callbacks.
- Feed/installer HTTP errors and untrusted TLS certificates reach the listener.
- An invalid archive signature is rejected after download.
- Serving a valid ZIP as `text/plain` causes an extraction failure; serving
  that archive as `application/zip` prepares the signed update successfully.

Download cases use Sparkle's automatic background download path, with explicit
fixture settings, so tests can run on a locked Mac. Startup cases verify the
native callback; they do not assert that a human can see the update dialog.
The successful update waits for the app's regular exit and may replace the
temporary fixture app with version 2.0.0 afterward.

Use `--cases bad-signature,wrong-content-type,success` for a focused rerun.
Use `--source /path/to/auto_updater` to test the checkout's macOS platform
implementation in place of the public package.

## Windows

Run the **Reproduce remaining updater issues** workflow, or use PowerShell 7
on a Windows desktop with Flutter 3.50.0, Visual Studio, .NET, Git's OpenSSL,
and `RUNNER_TEMP` pointing to a disposable directory:

```powershell
./.github/fixtures/remaining_issues/run_windows.ps1 -Architecture x64
```

The workflow tests x64 and Arm64 separately. It verifies the native update
callbacks, HTTP/TLS/signature errors, and a signed per-user MSI upgrade.
A deliberately failing MSI first requests normal application shutdown but
returns installer status 1603 and leaves version 1.0.0 installed. The same
MSI without the failure property must then upgrade to version 2.0.0 and log
installer status 0. JSON, process logs, MSI logs, and the public package lockfile
are uploaded as workflow artifacts.

The MSI installs only a marker under
`%LOCALAPPDATA%/LeanFlutterRemainingIssues` and its own per-user registry key.
On an Arm64 host, use a native Dart SDK as the workflow does.

These controlled failures establish causes of the reported symptoms. They do
not establish which cause affected an original report without its feed,
installer, configuration, or logs.
