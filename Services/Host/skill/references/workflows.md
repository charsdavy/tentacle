# Tentacle workflows

- For parallel tests, inspect the target, then use `tentacle run --target ID --split below --label tests --wait -- make test`. Use an existing isolated worktree with --cwd for independent edits. Never delete a worktree with unreviewed changes.
- For handoff use tentacle_publish_handoff with the goal, worktree and verification scope. Use tentacle_inspect_handoff to check the recipient and state before completing it with tentacle_complete_handoff.
- For review use tentacle_get_sibling_diff. Review the actual diff and report file and line evidence with tentacle_submit_verdict. Use tentacle_ask_human when the choice requires the user.
- For monitoring use `tentacle events --json --type program.changed`. Save seq. On a gap refresh ls and activity to rebuild state. The stream does not replay offline events.
