#!/usr/bin/env python3
"""Exercise #60/#79 and shared #80 failures in real macOS Release apps."""

import argparse
import base64
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time


def run(*args, cwd=None, env=None, log=None):
    result = subprocess.run(args, cwd=cwd, env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if log:
        Path(log).write_text(result.stdout)
    if result.returncode:
        raise RuntimeError(f"{args[0]} failed:\n{result.stdout[-7000:]}")
    return result.stdout


parser = argparse.ArgumentParser()
parser.add_argument("--workdir", type=Path)
parser.add_argument("--source", type=Path, help="Use this checkout's platform implementation")
parser.add_argument("--repeat", type=int, default=3)
parser.add_argument("--cases", help="Comma separated cases for a focused rerun")
options = parser.parse_args()
root = options.workdir or Path(tempfile.mkdtemp(prefix="auto-updater-remaining-macos-"))
root.mkdir(parents=True, exist_ok=True)
fixture = Path(__file__).resolve().parent
app = root / "app"
print(f"Evidence directory: {root}", flush=True)
if not app.exists():
    run("flutter", "create", "--no-pub", "--platforms=macos", "--org",
        "dev.leanflutter.remaining", "--project-name", "updater_issue_probe", str(app))
(app / "pubspec.yaml").write_text("""name: updater_issue_probe
publish_to: none
version: 1.0.0+1
environment:
  sdk: ^3.14.0
dependencies:
  flutter:
    sdk: flutter
  auto_updater: 2.0.0
  auto_updater_sparkle: 1.0.0
  ffi: ^2.1.4
  winsparkle: 0.2.0
""")
if options.source:
    (app / "pubspec_overrides.yaml").write_text(
        "dependency_overrides:\n  auto_updater_sparkle:\n    path: "
        + str(options.source.resolve() / "packages/auto_updater_sparkle") + "\n")
else:
    (app / "pubspec_overrides.yaml").unlink(missing_ok=True)
shutil.copyfile(fixture / "probe.dart", app / "lib/main.dart")
openssl = shutil.which("openssl")
key = root / "signing-key.pem"
public = root / "public.der"
if not key.exists():
    run(openssl, "genpkey", "-algorithm", "ED25519", "-out", str(key))
run(openssl, "pkey", "-in", str(key), "-pubout", "-outform", "DER", "-out", str(public))
public_key = base64.b64encode(public.read_bytes()[-32:]).decode()
plist_path = app / "macos/Runner/Info.plist"
plist = plistlib.loads(plist_path.read_bytes())
plist.update(SUPublicEDKey=public_key, SUEnableAutomaticChecks=False,
             SUAutomaticallyUpdate=True, SUAllowsAutomaticUpdates=True,
             SUVerifyUpdateBeforeExtraction=True,
             NSAppTransportSecurity={"NSAllowsLocalNetworking": True})
plist_path.write_bytes(plistlib.dumps(plist))
for name in ["Release.entitlements", "DebugProfile.entitlements"]:
    path = app / "macos/Runner" / name
    entitlements = plistlib.loads(path.read_bytes())
    entitlements.pop("com.apple.security.app-sandbox", None)
    path.write_bytes(plistlib.dumps(entitlements))
run("flutter", "pub", "get", cwd=app, log=root / "pub-get.log")
print("Building Release consumer", flush=True)
run("flutter", "build", "macos", "--release", cwd=app, log=root / "build.log")
bundle = app / "build/macos/Build/Products/Release/updater_issue_probe.app"
update_dir = root / "update"
update_dir.mkdir(exist_ok=True)
updated = update_dir / bundle.name
if updated.exists():
    shutil.rmtree(updated)
run("ditto", str(bundle), str(updated))
path = updated / "Contents/Info.plist"
data = plistlib.loads(path.read_bytes())
data.update(CFBundleVersion="2.0.0", CFBundleShortVersionString="2.0.0")
path.write_bytes(plistlib.dumps(data))
run("codesign", "--force", "--deep", "--sign", "-", str(updated))
archive = root / "update.zip"
run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(updated), str(archive))
signature_file = root / "update.sig"
run(openssl, "pkeyutl", "-sign", "-inkey", str(key), "-rawin", "-in", str(archive),
    "-out", str(signature_file))
signature = base64.b64encode(signature_file.read_bytes()).decode()
cert = root / "cert.pem"
cert_key = root / "cert-key.pem"
run(openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
    "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
    "-keyout", str(cert_key), "-out", str(cert))

cases = ["invalid-key"] + ["check-immediate", "check-delayed"] * options.repeat + [
    "feed-404", "installer-403", "installer-404", "bad-signature",
    "feed-tls", "installer-tls", "wrong-content-type", "success",
]
if options.cases:
    cases = options.cases.split(",")
evidence = []
runs = root / "runs" / str(time.time_ns())
runs.mkdir(parents=True)
for index, case in enumerate(cases):
    name = f"{index:02d}-{case}"
    result = runs / f"{name}.json"
    environment = dict(os.environ, UPDATER_CASE=case, UPDATER_RESULT=str(result),
                       UPDATER_INSTALLER=str(archive),
                       UPDATER_SIGNATURE=signature, UPDATER_CERT=str(cert),
                       UPDATER_CERT_KEY=str(cert_key))
    running_bundle = bundle
    if case == "invalid-key":
        running_bundle = root / "invalid-key" / bundle.name
        if running_bundle.exists():
            shutil.rmtree(running_bundle)
        run("ditto", str(bundle), str(running_bundle))
        info = running_bundle / "Contents/Info.plist"
        data = plistlib.loads(info.read_bytes())
        data["SUPublicEDKey"] = "not-a-valid-public-key"
        info.write_bytes(plistlib.dumps(data))
        run("codesign", "--force", "--deep", "--sign", "-", str(running_bundle))
        environment["UPDATER_EXPECT_STARTUP_ERROR"] = "EdDSA public key is not valid"
    process = subprocess.Popen([str(running_bundle / "Contents/MacOS/updater_issue_probe"),
                                "-AppleLanguages", "(en)"], env=environment,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        output, _ = process.communicate(timeout=45)
    except subprocess.TimeoutExpired:
        process.kill()
        output, _ = process.communicate()
    (runs / f"{name}.log").write_text(output)
    record = json.loads(result.read_text()) if result.exists() else {"case": case}
    record["exitCode"] = process.returncode
    evidence.append(record)
    print(json.dumps(record), flush=True)
(runs / "results.json").write_text(json.dumps(evidence, indent=2))
(root / "latest-results.json").write_text(json.dumps(evidence, indent=2))
if any(item["exitCode"] for item in evidence):
    raise SystemExit(1)
