# Historical migration fixtures

- `v1.conf` and `v1.plist` reproduce the configuration block and LaunchAgent from commit `26c82d1` (v1.5).
- `v2.conf` and `v2.local.conf` reproduce the inline defaults and external configuration template from tag `v2.4.0`.
- `v3.conf` reproduces the defaults from commit `74aa41f` (v3.1.0).
- `v4-shadow.json` uses the schema-v1 encoder format supported by the native candidate at `8016c52`. The identifiers, paths and UUID are synthetic.

The test rewrites historical placeholder endpoints and home paths in an isolated directory. The fixtures are parsed as data. They are never sourced or executed.
