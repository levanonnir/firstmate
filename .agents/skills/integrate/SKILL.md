---
name: integrate
description: >-
  Dispatch a petit-core provider integration built end to end by petit-core's own /integrate prompt.
  Use when the captain invokes /integrate <provider> or asks to integrate, connect, or add a provider (invoicing, payments, or messaging, such as FinBot, YeshInvoice, a payment gateway, or an SMS provider) to petit-core.
argument-hint: "<provider>"
user-invocable: true
---

# integrate

The procedure lives in petit-core, not here: `.ai/prompts/integrate.md`, which petit-core's setup and checkout hooks expose as `/integrate` in every petit-core worktree for Claude Code and Codex.
This skill only routes the captain's ask into an ordinary ship task; it adds no lifecycle of its own.

1. Resolve the project as petit-core and the provider name from the captain's words; ask one concise question only when the provider is unclear.
2. Run normal section 7 intake: a ship task, with delivery mode, `yolo` posture, and branch prefix from the registry.
3. Put the captain's ask in `## Captain's intent`.
   In `## Firstmate spec`, say only: run `/integrate <provider>` in the worktree (read `.ai/prompts/integrate.md` directly if the alias is missing) and follow it end to end.
4. Spawn and supervise as usual.
   The prompt's human steps (provider sign-up, sandbox keys stored with `scripts/secret set`) return as a worker blocker; file each as a `--type do` captain ask, never relay or request a credential in chat.
5. After merge, the prompt's hand-off sends the new provider flag to the launch owner for a pilot; tell the captain the flag name and that it is off by default.
