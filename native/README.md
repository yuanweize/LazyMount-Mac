# Native development

Use the repository root, a macOS login account, Xcode with Swift 6, Python 3 and the Apple command line tools. The deployment target is macOS 13. SDK and DiskImages2 capabilities vary by host. SwiftPM resolves the [pinned packages](Package.resolved). Icon packaging uses sips and iconutil.

## Build and test

```bash
swift test --package-path native
python3 -m unittest discover -s tests -v
bash native/scripts/build-preview-app.sh
python3 native/scripts/test-runtime-ipc.py native/.build/preview/LazyMount.app/Contents/MacOS/lazymount-runtime
```

[Version and build number](scripts/version.sh) are shared by packaging and CI. The script name, output folder and bundle identifier retain their original names for upgrade compatibility. The build produces a host bundle under `native/.build/preview`. It reads `LAZYMOUNT_SIGN_IDENTITY` or the per-user fingerprint in `~/.config/lazymount/signing-identity`. A missing pin defaults to ad hoc signing. A configured but invalid identity fails the build. Signed local ZIPs stay in `native/.build/dist/local`. Never upload them.

For distribution, prefer the two native runner artifacts from one successful workflow on the tagged tree. The arm64 job supplies corresponding SMB sources. Verify both ZIP sidecars before generating a combined checksum file in an empty staging directory. For local reproduction, build both architectures explicitly. Only distribute the two ad hoc ZIPs, the matching SMB sources and SHA256SUMS from the top level of the distribution directory. Use a clean checkout. Cross-compilation alone does not establish hardware acceptance.

```bash
LAZYMOUNT_SIGN_IDENTITY=- bash native/scripts/build-preview-app.sh --arch arm64
LAZYMOUNT_SIGN_IDENTITY=- bash native/scripts/build-preview-app.sh --arch x86_64
# The source packager reads the default SwiftPM checkout.
swift package --package-path native resolve
bash native/scripts/package-sources.sh
source native/scripts/version.sh
(cd native/.build/dist && shasum -a 256 "LazyMount-$LAZYMOUNT_VERSION-"{arm64.zip,x86_64.zip,SMB-sources.tar.gz} > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
```

## Observation only

For a fresh GUI setup use the [bundled service](../docs/index.md). Developers can instead install a dedicated observation job with the following commands. Explicit observation disables activation and restoration. Only one service may own the socket.

```bash
bash native/scripts/install-preview.sh install
python3 native/scripts/install-runtime.py install
python3 native/scripts/install-runtime.py status
```

To remove this observation job run `python3 native/scripts/install-runtime.py uninstall`, quit the menu client, then run `bash native/scripts/install-preview.sh uninstall`. The app is archived. Private state survives. Rebuild and repeat the install sequence to upgrade an observer.

## Upgrade an Active dedicated agent

Build 29 adds a noninteractive rehearsal. Quit the menu client, leave the Runtime running and run `python3 native/scripts/install-runtime.py check-upgrade` against the signed preview. It checks the identities, configuration, worker access, queues and installed Runtime without stopping the job. A failed check blocks replacement. When Rclone is offline, diagnose the existing owner and restore its normal mount first. An empty cache directory alone cannot establish queue health. Never start a second writer.

Use the signed `lazymountctl status` for per-volume `recovery` evidence. Dates are ISO 8601. The last connection requires a typed, verified mount or remount in the retained journal. Older services lack scheduling metadata. `refresh` requests an observation, `retry ID` requests the same guarded mount as `mount ID`, and `reconnect ID` requests a normal remount. A submitted operation still needs verification.

For a previously migrated installation with the same signing pin, verify reads and idle transfers, avoid new writes and quit the menu app. Keep the original LaunchAgent and configuration. Run the following as the login user.

```bash
bash native/scripts/build-preview-app.sh &&
python3 native/scripts/install-runtime.py check-upgrade &&
python3 native/scripts/install-runtime.py upgrade &&
python3 native/scripts/install-runtime.py status &&
open "$HOME/Applications/LazyMount.app" --args --open-manager
```

The installer checks existing designated requirements, the job definition and pending work. Starting with Build 22, the signed candidate worker must also verify unattended SMB access and the authenticated idle Rclone queue before the installer stops an active agent. A matching certificate alone cannot prove these permissions. Build 28 distinguishes a missing/rejected credential from a Keychain approval required by the candidate. Only for the latter, run `python3 native/scripts/install-runtime.py authorize-upgrade` while logged in at the Mac; it requests the missing grant through macOS and repeats the check without interaction. A missing credential requires reconnecting the share instead. Either path leaves the running owner untouched. The installed service must independently report an idle queue before upgrade. Keep both bundles and the cache intact. It archives the old bundle and restarts the dedicated service. Check the returned mode, all identities, permissions and remote queue again. If recovery is required, inspect the job and journals first. Keep a single owner and use a matching signed rollback bundle. See [migration and rollback](../docs/engineering/native-runtime.md#migration-and-rollback).

## Additional checks

```bash
strings_dir="$(mktemp -d)"
swift build --package-path native -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$strings_dir"
python3 native/scripts/check-localizations.py --release --compiler-strings "$strings_dir" --bundle native/.build/preview/LazyMount.app
python3 native/scripts/test-rclone-status.py
python3 native/scripts/test-rclone-replay.py
```

Use a fresh compiler output directory and clean build for complete extraction. LazyMount 4 requires the complete nine-language matrix. The release check compares compiler keys, substitutions, declared localizations and packaged tables. Independent language review remains open. The Rclone tests require a compatible local binary. Use `python3 native/scripts/test-samba-apfs.py --interruptions` only with disposable Docker storage. Real mount diagnostics can create files and cause load. Reserve those for authorized, backed-up test volumes.

[Evidence and outstanding gates](../docs/engineering/native-release-checkpoint.md) · [Contributor checklist](../CONTRIBUTING.md)
