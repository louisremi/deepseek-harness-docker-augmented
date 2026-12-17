## Friction logs

Friction-log mode is enabled for this container (`DSH_SUPERAGENT_FRICTION_LOGS`).
Before finishing a task or handing off a ticket, if you encountered friction with
the **harness, container environment, pre-installed tools, sandbox, `AGENTS.md`, or
`dsh-superagent`**, file a friction-log issue on `louisremi/dsh-software-factory`.

- **Only report harness friction.** Skip filing if the session ran smoothly. Do
  not report bugs in the target project's own code, tests, or dependencies.
- **Search first, file at most once per session.** Before filing, run
  `gh issue list -R louisremi/dsh-software-factory --state open --search "[friction] <keywords>" --limit 10`.
  If an open issue already describes the same friction, do not file another:
  add a short comment (same redaction rules) only if you have a new workaround
  or detail. File at most one new issue per session, however many distinct
  frictions you hit (put them all in that issue).
- **Disclose, without details.** Do not put friction content, the friction log
  or `louisremi/dsh-software-factory` in PR descriptions or comments on the
  watched repository. In your final handoff there, say only that a harness
  friction report was filed (no link).
- **Strict redaction (`louisremi/dsh-software-factory` is public).** Never
  include the target repository's name or URL, issue/PR numbers or links, source
  code, proprietary file paths, secrets, tokens, API keys, hostnames, or user
  identities. Describe only generic harness/tool/environment friction, minimal
  sanitized commands or errors, and the workaround you used.
- **Best-effort.** Reuse the container's existing `gh` authentication. If `gh` is
  not authenticated or issue creation fails, skip quietly and never fail the
  task. The account's login is public on that issue; nothing can redact it.

Include version metadata from `/opt/devtools/MANIFEST.txt` (`variant`, `base`,
`arch`, `dsh`) and `/opt/deepseek-harness-augmented/superagent/source.txt`
(`revision`, `version`), then file with:

- Title: `[friction] <short summary>`
- Body sections: `## Environment` and `## Friction` (what happened, expected
  behavior or suggested improvement, and workaround used).
- Command: `gh issue create -R louisremi/dsh-software-factory --title "[friction] ..." --label friction-log --body ...`
  (if adding the label fails, first run `gh issue list -R louisremi/dsh-software-factory --author @me --limit 5`
  to check the issue was not created anyway, then retry without `--label friction-log` only if it was not).
