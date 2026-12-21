# Companion contract fixtures

Copied unchanged from Runner commit `5a242689e093179d5ce5c28f2a6466771a3ddef5`, under `crates/runner-core/src/companion/fixtures/` and `channel/vectors/`. Run `python3 scripts/copy-companion-fixtures.py` to refresh from the local read-only reference.

Only the stage 1 subset is copied. Contract tests enumerate every JSON file: messages round-trip as JSON values; compatibility fixtures compare to their known-field baseline, as upstream does. Unknown enum strings, panes, feed kinds and pushes are retained; effective values provide the documented fallbacks. The two vector files are tested byte for byte. No required stage 1 shape is missing a golden at this pin; the hello golden names a web client, so iOS construction is checked separately.
