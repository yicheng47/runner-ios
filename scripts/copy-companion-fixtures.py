#!/usr/bin/env python3
"""Copy the stage 1 contract without changing or checking out the Runner repo."""
import argparse
from pathlib import Path
import subprocess

COMMIT = "5a242689e093179d5ce5c28f2a6466771a3ddef5"
IMAGES_COMMIT = "4e4839f3fd18790d356a1f607e1c5276ea4c06a3"
IMAGES = """upload_start upload_start_unbound upload_chunk upload_cancel terminal_paste_uploads
post_uploads attachment_fetch result_upload_start result_terminal_paste_uploads feed_appended_attachments
result_attachment_fetch""".split()
CLIENT = """hello overview_request feed_request follow unfollow answer post post_everyone
attach attach_if_free input take_control viewport detach ping v1_without_later_fields unknown_control
close stop resume restart fork rename archive pin stop_mission resume_mission link_mission unlink_mission
catalog start_chat start_chat_role start_chat_minimal start_mission start_shell move layout layout_split""".split()
HOST = """welcome pong result_empty result_session result_resume_mission result_overview result_feed result_feed_start error_not_found
error_bad_request error_bad_request_body error_unknown_request error_not_running error_failed
unsupported_version overview_push overview_without_sidebar unknown_sidebar_kind status feed_appended
feed_entry_too_large snapshot snapshot_final snapshot_rep snapshot_rep_unfinished output resized
resized_desktop resized_browser resized_none closed closed_stopped closed_archived closed_unknown
result_catalog result_mission unknown_status unknown_reason unknown_push unknown_push_string_id unknown_controller
unknown_closed_reason unknown_error_code unknown_overview_enums unknown_pane unknown_feed_kind""".split()
COMPAT = {"unknown_field": "hello", "unknown_field_start_chat": "start_chat", "unknown_field_status_id": "status",
          "unknown_fields_resized_you": "resized", "unknown_fields_resized_desktop": "resized_desktop",
          "unknown_fields_resized_browser": "resized_browser", "unknown_fields_resized_none": "resized_none"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runner-repo", type=Path, default=Path(__file__).resolve().parents[2] / "runner")
    args = parser.parse_args()

    def git(*arguments):
        return subprocess.check_output(["git", "-C", str(args.runner_repo), *arguments])

    commit = git("rev-parse", f"{COMMIT}^{{commit}}").decode().strip()
    if commit != COMMIT:
        raise SystemExit("pinned commit does not match")
    root = Path(__file__).resolve().parents[1] / "RunnerTests/Fixtures/companion"
    root.mkdir(parents=True, exist_ok=True)
    for name in CLIENT + HOST + list(COMPAT):
        path = f"crates/runner-core/src/companion/fixtures/{name}.json"
        (root / f"{name}.json").write_bytes(git("show", f"{commit}:{path}"))
    for name in IMAGES:
        path = f"crates/runner-core/src/companion/fixtures/{name}.json"
        (root / f"{name}.json").write_bytes(git("show", f"{IMAGES_COMMIT}:{path}"))
    for name in ("channel", "cpace-b3"):
        path = f"crates/runner-core/src/companion/channel/vectors/{name}.json"
        (root / f"{name}.json").write_bytes(git("show", f"{commit}:{path}"))
    (root / "README.md").write_text(
        f"# Companion contract fixtures\n\nCopied unchanged from Runner commit `{commit}`, "
        "under `crates/runner-core/src/companion/fixtures/` and `channel/vectors/`. "
        "Run `python3 scripts/copy-companion-fixtures.py` to refresh from the local read-only reference.\n\n"
        "Only the stage 1 subset is copied. Contract tests enumerate every JSON file: messages round-trip as JSON values; "
        "compatibility fixtures compare to their known-field baseline, as upstream does. Unknown enum strings, panes, feed kinds "
        "and pushes are retained; effective values provide the documented fallbacks. The two vector files are tested byte for byte. "
        "No required stage 1 shape is missing a golden at this pin; the hello golden names a web client, so iOS construction is checked separately.\n",
        encoding="utf-8",
    )


if __name__ == "__main__":
    main()
