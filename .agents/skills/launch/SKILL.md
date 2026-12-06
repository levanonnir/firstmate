---
name: launch
description: >-
  Own petit-core feature launches end to end: detect a merged flag, plan and run its pilot, measure it, get the captain's roll-out, extend or kill call, and ship its release note.
  Use when the captain invokes /launch [flag] or asks about a launch, pilot, rollout, or release note; when a petit-core PR that adds a feature flag merges; and on the first heartbeat each day while the home's launch mode is shadow or owner.
argument-hint: "[flag]"
user-invocable: true
---

# launch

petit-core is the source of truth for every launch: its `FeatureLaunch` record holds the stage per brand, its `pilots` app is the only way a pilot changes who has a feature, and `docs/flows/pilots-flags/` owns the pilot lifecycle.
This skill keeps no parallel tracker and adds no lifecycle of its own; it turns launch work into ordinary scouts, ships, and captain asks.
The home's launch mode and board credential are defined in [`docs/configuration.md`](../../../docs/configuration.md#feature-launches-datalaunchmode-configlaunch-boardenv).

## Daily sweep

On the first heartbeat after 06:00 Asia/Jerusalem whose date differs from `data/launch/last-sweep`, write today's date there and dispatch a scout `launch-sweep-<yyyymmdd>` on petit-core.
`/launch` with no flag runs the same sweep now; `/launch <flag>` scopes it to that flag.
Its brief asks for, per flag in `feature_flags.yaml` and per open `FeatureLaunch`: the stage per brand, the next step and who owns it, each running pilot's reading against its success measure and guardrails, and any code gap (a missing analytics event, a bug found in the pilot).
The scout reads only, through petit-admin's read tools, Mixpanel, Twenty service requests, and the repository; in owner mode it may also create an inert draft pilot within the limits below (`create_pilot`, `add_pilot_candidates`), which reaches no salon until the captain approves it.
A missing petit-admin or Mixpanel credential returns as a worker blocker; file it as a `--type do` captain ask and never request a secret in chat.

In shadow mode stop after the report: file nothing and change nothing, and relay only a disagreement with the ops agent's launch skill that the captain should know about.

## Acting on the report (owner mode)

- **Pilot ready:** one `--type do` ask `launch-pilot-<flag>` that links the draft pilot on the staff Pilots page and states the plan: flag and what changed, 3-8 salons of one brand and why each fits, the success measure from real event names, guardrails, and length (14 days, at most 28). The captain approves every pilot's invitations there; firstmate never calls `approve_pilot`.
- **Code gap:** a petit-core ship through normal section 7 intake, named for the flag, with the pilot evidence in `## Captain's intent`.
- **Verdict due** (measure met, clearly missed, or end date): one `--type decide` ask `launch-verdict-<flag>` with the options roll out, extend once by up to 7 days, change the feature, or kill, and the numbers behind the recommendation.
- **Roll-out approved:** a ship or scout that proposes the per-brand schedule (`propose_launch`) and drafts the release note per brand with petit-core's release-note rules; the captain approves the launch on its approval page, and petit-core runs the schedule and publishes each note only after its brand rolls out.
- **Follow-up:** the next sweep confirms each brand went live and its note published, then closes the launch; a missed step is fixed or escalated the same day.

Keep one backlog item `launch-<flag>` per launch that needs action, and close it when the launch is done or killed.

## Limits

- At most 6 pilots running at once and at most 3 pilot or verdict asks a week; rank the rest by the product goals.
- A salon is in at most two pilots, only when they touch different screens.
- Never change a flag's targeting or run `sync_feature_flags`; who gets a feature changes only through a pilot or the approved schedule.
- Never invite or message salon owners outside the app, and never mention a pilot or usage numbers in a release note.

## Board

The Feature launches GitHub Project is a view, never a source.
Refresh it only as one batched run per sweep with the board credential from the configuration above; without it, skip the board and say so once.
Never write the board with the captain's own GitHub login, and never one call per field.
