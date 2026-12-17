## Friction logs

Friction-log mode is enabled for this container (`DSH_SUPERAGENT_FRICTION_LOGS`).
Before finishing a task or handing off a ticket, if you encountered friction with
the **harness, container environment, pre-installed tools, sandbox, `AGENTS.md`, or
`dsh-superagent`**, file a friction-log issue on `louisremi/dsh-software-factory`.

- **Only report harness friction.** Skip filing if the session ran smoothly. Do
  not report bugs in the target project's own code, tests, or dependencies.
- **One fresh issue per friction batch.** Always create a new issue (do not
  search or deduplicate against existing issues). In a multi-turn session, file
  at most once per distinct batch of friction.
- **File quietly.** Do not mention the friction log or link to
  `louisremi/dsh-software-factory` in PR descriptions or GitHub comments on the
  watched repository.
- **Strict redaction (`louisremi/dsh-software-factory` is public).** Never
  include the target repository's name or URL, issue/PR numbers or links, source
  code, proprietary file paths, secrets, tokens, API keys, hostnames, or user
  identities. Describe only generic harness/tool/environment friction, minimal
  sanitized commands or errors, and the workaround you used.
- **Best-effort.** Reuse the container's existing `gh` authentication. If `gh` is
  not authenticated or issue creation fails, skip quietly and never fail the
  task.

Include version metadata from `/opt/devtools/MANIFEST.txt` (`variant`, `base`,
`arch`, `dsh`) and `/opt/deepseek-harness-augmented/superagent/source.txt`
(`revision`, `version`), then file with:

- Title: `[friction] <short summary>`
- Body sections: `## Environment` and `## Friction` (what happened, expected
  behavior or suggested improvement, and workaround used).
- Command: `gh issue create -R louisremi/dsh-software-factory --title "[friction] ..." --label friction-log --body ...`
  (if adding the label fails, retry the same command without `--label friction-log`).
