# `app/` — the delivery tier

**Status: partly built.** Check [`docs/current_progress.md`](../docs/current_progress.md)
before assuming anything here exists.

```
app/simulation/   DevMatch, StreamNames — the ONLY code both web and runner touch
app/runner/       MatchRunner (4 Hz loop), CommandConsumer, ViewBroadcaster — bin/match_runner
app/kafka/        CommandProducer, EventProducer — web and runner side; KafkaConnection — brokers and auth for every client
app/controllers/  Consoles, Commands, Loadouts, LoadoutDrafts, MatchResets, Crews, CrewDrafts
app/channels/     OperationChannel — read-only, telemetry out, backfills a joining client
app/components/   Frame::{Nav,Strip,Feed,Places,Placeholder}Component; PlacePanelComponent -> InstrumentComponent -> Instruments::*, LeverComponent, CrewRowComponent
app/models/frame.rb  the layout's frame for one page — which machine, which screen, its strip
app/models/console_places.rb  the console's panel cut by place
app/services/     Outfitting, ProgressionDigest, WoundList, GrudgeList — resolved arguments, never params
app/javascript/   controllers/{stream,gauges,levers,crew,places,feed,outfit}_controller.js, console/, channels/consumer.js
```

`ls app/models/` is the truth. **Match runtime state never touches Postgres** — it lives in the
runner's memory and snapshots to Kafka — so what earns a table is the durable, low-volume stuff a
player keeps between matches: what they own (`loadout`, `unlock`, `roster`), what they have done
(`match_run`, `incident`, `progress`, `award`), and what happened to their crew
(`minion_condition`). Anything per-tick belongs on the `Ledger` inside the sim instead.

**Zeitwerk treats every directory under `app/` as an autoload root**, so
`app/runner/match_runner.rb` defines `MatchRunner`, not `Runner::MatchRunner`. Don't fight it —
name things unprefixed, exactly as `app/jobs/foo_job.rb` gives `FooJob`.

`app/simulation/` is separate from `app/runner/` on purpose: it is genuinely shared, and
putting a class the controller depends on inside `app/runner/` would lie about the boundary.

The design for all of it is [`docs/architecture.md`](../docs/architecture.md) §6–§10. It was
written before the simulation rewrite and is unaffected by it.

## Controllers are routing, not logic

**Every action is one of the seven: `index`, `show`, `new`, `create`, `edit`, `update`,
`destroy`.** There are no others. An action named for a verb in the domain — `fit`, `preview`,
`reset`, `publish` — is a signal, and it means one of two things:

1. **A resource is missing.** Name the noun the verb acts on and the verb becomes standard.
   "Fit these parts" is `update` on a **loadout**. "Grant a blueprint" is `create` on an
   **unlock**, and revoking it is `destroy`. If a verb resists this, the noun is usually a
   *decision* or a *draft* rather than a record — those are resources too.
2. **The work belongs somewhere else.** Lift it into the model of the underlying resource, or
   into a service object beside it.

**A controller may express routing, authorisation, parameter permitting, and which template or
redirect follows. Nothing else.**

> **Authorisation is a `before_action`, and the rule lives on the model.** `current_player`,
> `current_operation`, `require_viewer!` and `require_operator!` are on `ApplicationController`;
> `Operation#operable_by?` / `#viewable_by?` decide. **404 for a machine you cannot see, 403 for
> one you can see but may not touch** — not leaking existence is the right default, and a
> spectator reaching for a lever should be told *"not yours"* rather than *"no such thing"*.
>
> Four controllers used to answer this by comparing a path segment against `DevMatch::ID`. Four
> copies of a rule with no owner, and the reason a second operation could not exist. See
> [`design_sketches/operator_identity.md`](../docs/design_sketches/operator_identity.md). No domain rules, no multi-step orchestration, no assembling a
view's data out of three collaborators. If an action needs more than a few lines, the lines are
in the wrong file.

> Written down after `ComponentsController#fit` grew an ownership check, a workshop query and a
> per-slot candidate list on top of the validate/store/reset sequence it already had. Each
> addition was individually reasonable and the total was not, which is how this always happens —
> **the rule is here so the first one gets refused, not the fifth.**
>
> Applying it retired three non-standard actions: `components#show`/`#fit` became
> `loadouts#edit`/`#update` plus `loadout_drafts#create`, and `matches#reset` became
> `match_resets#create`. `MatchesController.reset_command` — domain work living on a controller —
> moved to `DevMatch`. The work went to `Outfitting`.

The counter-pressure to watch for: a thin controller that delegates to a fat `params`-aware
service is the same problem moved. A service object takes **resolved arguments**, never
`params`, and never touches `session`, `request` or `flash` — that is what keeps it testable
without a request and reusable from a rake task.

## The boundary

```
lib/reactor_sim/   PURE RUBY. Knows nothing about Rails, Kafka or the web.
app/               May call into the sim. The sim never calls back.
app/runner/        Thin Rails-booted host: Kafka client + tick loop + broadcast.
```

The engine is **not** a separate service — the separation that matters is a module boundary,
not a network boundary. A network hop inside a 250 ms control loop costs latency and
debuggability while buying nothing at this scale.

**Never reach into raw simulation state from here.** Only projections leave the sim:
`op.project(viewer:, tick:)` → `PlayerView` → `delta_from(previous)`. Shipping raw state and
filtering in the view layer would leak ground truth into the browser and turn a game-design
lever into a client concern. `op.telemetry` is for the runner's stdout and specs, never a
client.

## Process roles — one codebase, one image

```
web (Puma)        controllers, ViewComponents, ActionCable
runner            tick loop, hosts lib/reactor_sim, owns match state
consumers (Karafka)  persistence, archival, analytics
```

## The panel problem, and why rebuilding a Match in the web process is sound

The runner owns the only `Match`, in another process, so the web tier **cannot** call
`match.panel` — and the panel is what the console page needs to render at all.

`DevMatch.panel` therefore rebuilds a throwaway match just to ask it. That is sound for one
checkable reason: **`Operation#panel` reads only configuration.** It maps over frozen
instrument and control-point objects and never touches `@state`, so the same builder with the
same options returns byte-identical chrome regardless of seed, tick, or match history.
Verified: a cold engine and one 500 ticks into a hot run produce identical panels, as do two
different seeds.

**The one thing that must not differ between the processes is `chassis:`**, which changes both
which diagnostics exist (`condenser_vacuum` is atmospheric-only: 20 instruments vs 19) and the
pressure gauge's full-scale reading. That is why both processes read it through
`DevMatch.chassis` and never from `ENV` directly.

**`REACTOR_DEV_ENGINE=1` is the same kind of switch**, read only through `DevMatch.dev_engine?`
and ignored outside development and test. It adds the developer's engine to the match and ropes
the pit to it instead of to the steam engine, and a second to the open pit's line shaft, which
nothing else turns yet. The runner provisions the match's `Operation` rows
at boot, so the console appears and disappears with the flag. **A machine with no assembler has
no outfitting or crew screen** (`Operation#fittable?`): the console hides both links, the
fitting screens 404 through `require_fittable!`, and on a fitting screen its nav pill goes to its
console (`Frame#screen_for`).

> **`loadout:` is the second thing, and it came due in stage 4.** A player now chooses the
> configuration on the outfitting screen, which is exactly the moment the old TODO warned about.
> It stays sound with one word changed: **the panel is a pure function of the LOADOUT**, so two
> processes reading the same stored loadout cannot disagree. `DevMatch.panel` is therefore
> memoised **per (operation, loadout)**, not per process. Verified — removing the safety valve
> takes the panel from 21 instruments to 19, and two operations of the same kind and loadout
> return identical chrome apart from their own id.
>
> **The key has to name what was actually built.** A first cut keyed on `[operation, loadout]`
> and then called `build` with no arguments, so asking for a different loadout got a fresh cache
> entry holding the *stored* machine's panel — a cache answering the question it was not asked.
>
> What remains is a race rather than a design flaw: save a loadout and the console renders the
> new panel over the old machine for a tick or two until the reset lands. The real fix is still
> the panel coming *from* the runner — published to a compacted topic, or sent over the channel
> on subscribe — which is where this goes when matches are created on demand.

## Match setup

```
GET   …/matches/:match_id/setup/edit    the season
PATCH …/matches/:match_id/setup         set it, and rebuild the match
```

**Match-level, because one sky covers every machine in it.** `MatchSetup` holds the season (the
climate's seasons come from the sim's content, not a list here); `DevMatch.build` passes it to
every fittable operation as `conditions:`, and the reset command carries it once, as
`"conditions"`, beside the per-operation specs. Saving it rebuilds the match through
`DevMatch.request_reset!`, the one path a reset takes, so the season is chosen before the crew
and the rig are outfitted for it. The weather inside the season is the seed's.

## Wounds across matches

**Taken in play, written down, handed back, healed.** `WoundList` (in `ProgressionConsumer`) writes
every wound a `minion_hurt` names to a `Wound` row — written at the depth reported, keyed by the run
and the wound's place among the person's (`slot`), or by its own row for a wound carried in (`ref`),
so a replay changes nothing and a wound that deepens is the same row. `DevMatch` hands the account's
wounds to every crewed machine as `wounds:`, and the reset command carries them once, as
`"wounds"`. Each match start heals them (`Wound.heal!`, through `Wounds.heal`, faster for
`regeneration`, slower for `slow_healer`) **before** the reset command is built, so the match being
built is the one a severe wound comes back to lesser. **Somebody is unavailable while any wound would
carry them out** (`Wound.remaining_for`, which the crew screen and `DevMatch#available` read), for as
many matches as it takes to heal below that. The standin carries nothing.

## Grudges across matches

**Formed in play, written down, handed back, worn away.** `GrudgeList` (beside `WoundList` in
`ProgressionConsumer`) writes each `grudge_formed` to a `Grudge` row per owner, holder and target —
person ids, never standins — idempotent per run and tick, because the stream is at-least-once.
`DevMatch` hands the account's grudges to every crewed machine as `grudges:`, and the reset command
carries them once, as `"grudges"`, for the same reason it carries the season. Each match start
fades them (`Grudge.fade!`, by the holder's spite through `Animosity.faded`) beside the healing of
wounds. Race and authored grudges are content and never written here. **Nothing shows them
yet** — a report and a recruitment screen are where they belong.

## The outfitting screen

```
GET   …/operations/:id/loadout/edit    the screen
PATCH …/operations/:id/loadout         fit it, and rebuild the engine from cold
POST  …/operations/:id/loadout_draft   evaluate a build without storing it
```

**A machine's fittings are grouped under it and greyed while it is not fitted.** A slot that
`needs:` another (a shovel's boiler needs its dipper) is shown with "with the …" in place of
required or optional — "with a washhouse of 4 bays" where it needs its host to reach a figure
(`Outfitting#waiting_on`) — and its dropdown keeps the stored choice selected — a required one that
selected its first option would overwrite the choice on the next save. A slot group with no entry
of its own in `SLOT_GROUPS` is headed by its own name.

**The chassis is a choice on this screen, and it decides what slots exist** — the atmospheric
frame has a condenser and the high-pressure one does not. Two rules follow, and both were bugs
first:

- **Permit against the SUBMITTED chassis, not the stored one.** They differ for exactly one
  request — the one where a player changes frame — and permitting against the old chassis drops
  the slots only the new one has.
- **Carry through only the keys the submission contains.** Stage 4's rule that an unfitted slot
  is an explicit empty exists so removing the fusible plug and saving does not put it back. On a
  frame change it is wrong: the form was drawn for the *old* frame, so naming a slot it never
  offered sends an explicit empty for a question nobody asked — and switching to the atmospheric
  frame refused itself with *"Condenser is required and nothing is fitted."* A same-frame save
  names every slot anyway, because the form renders every slot, so nothing re-defaults.

**`Outfitting` does the work; the controllers route.** It takes an owner id and a parts hash —
never `params` — and answers everything the screen asks: what is fitted, what may be offered,
what is locked, what will not run, and `fit!`. That is what lets a rake task drive the same path
and a spec exercise it without a request.

It renders configuration only, exactly as the console does — `Assembly` answers every question
about the machine without building an operation, because most of what the screen shows is about
builds nobody has chosen.

**The order through the Fit button is the design: validate → store → reset.** A build that cannot
assemble never reaches the database, so a runner booting cold cannot inherit a machine the
validator already refused.

- **The loadout rides INSIDE the reset command, not merely referenced by it.** The runner has
  Rails booted and could read the `loadouts` table; it must not. The web process writes the row
  and *then* produces the command, so a runner reading the table would read it at whatever moment
  the record happened to arrive — a reset racing a save rebuilds the previous machine with
  nothing to show for it. `DevMatch.reset_command` builds the payload.
- **Two verdicts, reported apart.** "You have not unlocked this" and "this will not run" are
  different failures with different fixes; merging them into one list makes the first
  unactionable, because a player goes looking for a wiring problem that is not there. Ownership
  is checked **first**, for the same reason.
- **The dropdown filter is a courtesy; `Outfitting#locked` is the gate.** The form is a plain
  POST and anyone can submit any part id — a client-side-only filter is not a filter.
- **A locked part that is already fitted still appears in its dropdown**, flagged. Hiding it
  would report an error about something the player can neither see nor change.
- **The form's own action is Fit, and previewing is what the JavaScript overrides.** Previewing
  is inherently scripted — it fires on `change` — so degrading to "no live preview" is right
  where degrading to "cannot fit anything" would not be. `outfit_controller.js` borrows the form,
  points it at the draft resource, clears Rails' `_method` override so it posts rather than
  patches, and puts all three back.
- **An unchecked slot submits as an explicit empty, never as a missing key.** A partial loadout
  falls back to `slot.default` in `Assembly`, which would silently refit the part a player just
  removed.
- **`MatchRunner#reset` rescues `ReactorSim::Error`** so a loadout that somehow got past the
  controller cannot take every match on that runner down with it.

> **A button that overrides `formaction` needs the GLOBAL CSRF token, and a request spec cannot
> tell you that.** Rails mints *per-form* tokens scoped to the form's declared action and method.
> The outfitting form declares the preview path; the Fit button points elsewhere with
> `formaction`, so the token it carries is minted for the wrong path and verification refuses it
> with a 422. Passing `authenticity_token: form_authenticity_token` (no form options) supplies
> the global session token, which Rails accepts for any action.
>
> **CSRF verification is off in the test environment**, so a request spec passes with this
> broken. Drive the real server with curl instead: a request spec proves routing and behaviour,
> not that a browser can submit the form.

> **`permit` with the keys you mean, never `permit!` — and mass assignment is the lesser half.**
> `permit!` also admits **non-scalars**: `loadout[boiler][]=x` arrives as an Array, reaches
> `Assembly#normalise_part_id`, and `Array#to_sym` raises. On `fit` that is caught by the rescue;
> on the **preview** action, which has none, it is a 500 reachable by anyone who can open the
> page. `{"boiler": 1}` in a JSON body does the same through `Integer#to_sym`.
>
> `permit(*slot_ids)` fixes both at once, because `permit` only admits scalar values. Two habits
> that follow: **coerce a permitted value with `to_s` before treating it as an id**, since a JSON
> body can carry a number where a form always carries a String; and **check the parameter is an
> `ActionController::Parameters` before calling `permit` on it**, because `?loadout=x` makes it a
> String and `String#permit` does not exist. Malformed input should reach the validator as data
> and come back as "no such part", never as an exception.

**Run `bin/brakeman` before calling controller work done.** `bin/ci` does, but the feedback loop
is four seconds on its own and a scan that only runs on GitHub finds it far later.

## Blueprints: what a player owns

Progression lives entirely on this side of the boundary, and that is the design rather than an
accident — see [`design_sketches/blueprints.md`](../docs/design_sketches/blueprints.md).

- **`Blueprint` is a derived catalogue, never a hand-written list.** Every registered part,
  operation type, chassis and content archetype is unlockable, enumerated from the simulation's
  own registries. A second list would drift the first time somebody registered a part without
  looking, and it would drift *silently* — the new part simply unreachable, nothing failing.
  `rake blueprints:catalogue` prints it.
- **`Unlock` is `(owner_id, kind, blueprint_id)` and nothing else.** No quantity, no condition,
  no match id: owning a blueprint is the right to mint a **fresh instance**, it is never
  consumed by use, and nothing an instance accumulates comes back. A worn boiler between matches
  does not exist in this model.
- **A chassis id is scoped to its operation** (`steam_engine/high_pressure`). A chassis has no
  standalone existence, and two machines could each name a frame `standard` — unscoped, unlocking
  one would silently unlock the other.
- **The simulation must never learn about ownership.** `Assembly` answers *"will this build
  run?"*; the delivery tier answers *"are you allowed this part?"*. Two validators, and keeping
  them apart is what lets the first stay simple and the second stay testable without a player.
- **The gates live in `config/blueprints.yml`, not in `content/`.** A bill of materials and an
  achievement prerequisite per blueprint. `content/` is the simulation's own YAML and the sim
  must not learn what anything costs — but a bill may *name* a resource the sim knows, and that
  reference is checked when the catalogue builds. Prices are the one part of this system that
  genuinely is data: scalars, no logic, rebalanced constantly, and a rebalance should not be a
  change to `lib/reactor_sim` requiring both dev processes restarted.
- **A blueprint with no entry is an error; `materials: {}` is how something is free.** The
  difference between "decided to be free" and "nobody filled it in" has to survive in the file,
  for the same reason `content_spec` refuses a structural material with no temperature rating.
- **`DevPlayer.earn` goes through the gates; `grant` is an override.** Different words on
  purpose — if the only path bypassed the check, the check would have no live call site and
  would rot. `Achievement.earned?` **reads `awards` now** and the gate genuinely closes; the
  specs open it by granting a real `Award` rather than by stubbing. It returned `true`
  unconditionally until the event system was built, because nothing could observe a match
  closely enough to award anything — and the day it started telling the truth, two specs
  written against the stub failed, which was the point.
- **An achievement is earned on one kind of machine.** Its definition names `operation_type:`
  (required), and `ProgressionDigest` counts only that machine's records: a window
  (`AchievementAttempt`) is kept per operation, and a meter (`Progress`) folds per operation in a
  run and per kind of machine for the lifetime figure. A kiln catching in the pit opens nothing the
  stationary engine's drum can close.
- **An owner nobody can name has earned nothing.** `earned?(id, owner_id: nil)` is `false`, not
  true: there is no auth yet, and an unattributable gate should stay shut rather than open for
  everybody.
- **A roster is intent; availability is applied at build.** A minion too hurt to work stays in
  the `rosters` row and is dropped when the machine is built, so healing restores them with no
  second decision from the player. It must be applied in **both** `DevMatch.build` and
  `reset_command` — the runner rebuilds from the command payload, not from the table, so
  filtering only one of them fields somebody the screen has just refused.
- **Refusing and substituting are different statements.** Posting somebody unavailable is refused
  by the screen; leaving a post *empty* substitutes the standin silently, because that is a
  choice rather than a mistake.
- **Healing may not live in `DevMatch.build`.** The web process calls it to rebuild a `Match` for
  the panel and the roster, so healing there would let a player mend their crew by refreshing the
  page. `DevMatch.start!` is called where a match actually starts.
- **Minions come from `Content.hireable`, never `Content.minions`.** The last-resort standin is an
  ordinary individual in content — one resolution path rather than a special case in the engine —
  and `hireable: false` is the single field keeping it out of the shop. Enumerate all minions and
  you put the thing a player is *given* when they have nothing left on the list of things to buy.
- **Equipment and training are owned per minion, so their ids are scoped** — `jim/leather_apron`,
  exactly as a chassis id is scoped to its operation. That is what lets per-minion ownership use
  the existing `(owner_id, kind, blueprint_id)` triple with no migration. **The price is looked up
  by the bare item id** (`Blueprint.build(priced_as:)`): an apron costs what an apron costs, and
  pricing every pairing would put 39 identical lines in `config/blueprints.yml` today and need a
  fresh one whenever anybody hires a minion.
- **The standin is scoped for EQUIPMENT and not for training, and the split is the point.** Kit
  bought against `kobold_temp` is the pit's rack, not a man's wardrobe — the lamp cabin issues
  it to whoever the exchange sends, which is what a lamp cabin was for. A course is not like
  that: there is nobody for it to stay with. `Roster#standin` holds one kit for the whole
  roster and `DevMatch.issue_kit` merges it into every seat nobody was posted to, at the
  boundary rather than into the stored row — so raising the standard re-equips them all at
  once, and a seat's own choice still wins. The sim needs nothing for this: `Crew.resolve`
  already folds a posting's equipment whether or not it names anybody.
- **Operations come from `Operations.catalogued`, never `Operations.known`.** A spec rig registers
  globally and `known` includes it, so deriving from `known` made `spec/support/loop_rig.rb` an
  unlockable machine nobody had priced — which took the whole catalogue down, and **only in a
  full-suite run**, because nothing else loads that file.
> **`Blueprint.minions` enumerates people, never seats.** What a player unlocks is an individual;
> `crew_1` is a place on the payroll, sized by the fitted crew quarters. Because minion ids have
> been renamed before, `Crewing#candidates` skips ids the catalogue does not know — a stale
> `unlocks` row otherwise crashes the crew screen — and `rake blueprints:audit` finds them.
>
> **The crew screen asks the registry by TYPE**, never `Operations::SteamEngine` by name:
> `Operations.assembly_for(type, chassis:, loadout:)` answers what a build would be, and
> `Assembly#crew_capacity` how many seats it has. A second machine is then a registration rather
> than a branch here. See [`design_sketches/crew_capacity.md`](../docs/design_sketches/crew_capacity.md).

> **`rake blueprints:audit` after renaming anything.** Validation refuses to *create* a row naming
> a blueprint that does not exist, but nothing revalidates rows already in the table. A stranded
> row is not a crash; it is a player quietly missing something they earned, which is the class of
> bug that survives for months. The audit is deliberately **not** a boot check: building the
> catalogue reads the content YAML, which `config/initializers/reactor_sim.rb` keeps lazy on
> purpose, and a boot-time database read would be worse still.

## Rules that are easy to break silently

- **The tick clock never lives in a queue.** A self-enqueueing `TickJob` inherits Solid Queue's
  ~1 s polling jitter, and a retry produces a *double tick* — silent state corruption. The
  runner is a plain Ruby loop against a monotonic clock with an absolute deadline, so
  scheduling error never accumulates. Measured: 0.1–0.2 ms drift over 215 ticks.
- **Never close an rdkafka handle from inside a signal trap.** It is an FFI client with a
  background polling thread and closing a native handle in trap context deadlocks. A handler
  may only set a flag; teardown happens on the main thread after the loop exits.
- **The runner must never be wrapped in the Rails executor or reloader.** It calls
  `eager_load!` once at boot. A reload would swap constants under a live `Match` — the exact
  hazard `config/application.rb` cites for keeping the sim out of Zeitwerk.
- **Measure loop lateness at the top of the tick**, against when the tick was due to start.
  Measuring after the work but before the sleep reports the idle time instead — about −250 ms,
  and identically so whether the loop is healthy or slowly falling behind.
- **Broadcast synchronously from the runner.** `broadcast_*_later` routes through ActiveJob →
  Solid Queue → ~1 s polling, handing your realtime path a job queue's latency.
- **`config/cable.yml` must not use the `async` adapter in development.** It is in-process
  only, so a runner broadcasting from its own process reaches nobody, silently.
- **A reset swaps in a new `Match`, so re-read it from `@matches` before stepping.** Runner-addressed
  and simulation commands ride one log precisely so "reset, then open the throttle" means what it
  says; holding the object from before the barrier applies the throttle to the match that was just
  discarded, then steps and publishes it.
- **Commands are absolute intents, never deltas.** `set_control` with a `value`, never
  `adjust_control` with a `delta`. Absolute values make Kafka's at-least-once delivery harmless
  with no dedup table — this is the highest-leverage decision in the ingress design, and it is
  the same rule as the sim's idempotence invariant.
- **Offset commits happen after snapshotting**, with the command offset embedded in the
  snapshot record. Order is load-bearing for crash recovery.
- **`lib/reactor_sim` is not autoloaded.** `config/application.rb` ignores both `reactor_sim`
  and `reactor_sim.rb` — the ignore list matches exact paths, so both entries are needed. Reach
  it with an explicit `require "reactor_sim"`. Letting Zeitwerk manage it would make the sim
  reloadable in development, so a long-running runner could hold state built from unloaded
  constants.
- **Solid Queue is for deferred, non-realtime work only** — end-of-match writes, cleanup, email.
  A job queue for jobs, a log for events.

## The view layer

- **Where a region sits is in [`docs/reference/layout.md`](../docs/reference/layout.md)**, with
  the goal layout beside it. A change that moves, adds or fills a region updates it in the same
  change. The `.frame` grid in `app/assets/tailwind/application.css` places every region; a region
  is a component that never positions itself.
- **The frame is the layout's, not a page's.** `current_frame` (`Frame.for`) frames the page's
  machine, or the match's primary for match setup; a page yields its centre and `:left`. The nav
  row and strip, and the feed, are `data-turbo-permanent` with ids naming the machine, so they
  keep their subscription across one machine's screens and are replaced on another's.
- **The frame shows only its own machine's state.** Another player's output never reaches this
  player's strip.
- **One subscription, announced on `window`.** `stream_controller` merges each view and
  dispatches `reactor:view` (`{ state }`), `reactor:incidents` and `reactor:cleared`; a painter
  (`gauges`, `levers`, `crew`, `feed`) listens, and on connect sends `reactor:request` to be
  painted at once under a frame already live. Commands go back as `reactor:command`
  (`{ command }`), and only the stream posts them. **A permanent element is moved on every
  visit**, which disconnects and reconnects its controllers; the stream defers its teardown a turn,
  silent meanwhile so it never paints another machine's page, and a reconnect cancels it.
- **An instrument with a `role:` is the strip's** (`:weather`, `:output`); the console's place
  panels draw the rest. One home each on a screen.
- **The console is one place at a time.** `ConsolePlaces` cuts the panel by the `places:` and
  `place:` the sim derived: a `PlacePanelComponent` for each place and then The Works, or one panel
  for a machine with a single place, which has no places box. Every panel is in the page and one
  is shown, so a hidden one stays painted; an instrument on a way between two places is drawn in
  both, and `gauges` paints every element for an id. `places` keeps the choice per machine in
  `localStorage`; `crew` moves each person's row into their place's panel and lists who is on
  the way.
- **The page renders chrome only.** Not one simulation value reaches it from the controller;
  every gauge starts at `—` and fills when the first projection arrives. Cheap to serve, and
  impossible to serve stale.
- **Driven by `panel[:instruments]`, never a hardcoded list.** High-pressure has 12 gauges,
  atmospheric 13. `InstrumentComponent` is a dispatcher on `chrome[:kind]`, and an unknown kind
  **raises** — a gauge silently missing from a control panel is the worst failure this page has.
- **`with_collection_parameter`** is required on `InstrumentComponent` and `LeverComponent`:
  `with_collection` otherwise derives the parameter from the class name and passes `instrument:`
  to an initializer that wants `chrome:`.
- **Needles position via one CSS custom property** (`--fraction`) with a 250 ms transition. That
  transition *is* the tweening — at 4 Hz it bridges exactly one tick for zero JS. Writing a
  custom property also avoids the layout that animating a width would cost.
- **`ProseComponent` must never infer severity** from a phrase's position. `Displays::Prose`
  withholds its phrase list on purpose; reconstructing it would hand back exactly the
  information the display exists to hide. **The one thing it sends is its `calm:` phrases**, which
  its author declared and the places box compares a reading against — nothing about the rest.
- **Tailwind cannot build classes from runtime strings** — map colour symbols to classes in
  Ruby (`LampComponent::COLOURS`), never interpolate into a class attribute.

## Realtime protocol, in one line each

- **Continuous telemetry** → JSON deltas over ActionCable, written into gauge elements by
  Stimulus. No interpolation buffer at any stage: buffering trades a full tick of display lag
  for smoothness, the wrong trade in a game about time pressure. Some instruments should stay
  unsmoothed deliberately — a twitchy needle is a diagnostic signal.
- **Discrete events** (incidents, alarms, chat) → Turbo Stream HTML. This is where
  ViewComponent and Turbo earn their place.
- **Input** → `POST /matches/:id/commands` via Stimulus `fetch` → authorize → produce to
  `match.commands` → `202 Accepted`. Optimistic UI moves the control immediately in a `pending`
  style; the next authoritative projection confirms or corrects it. That is what makes a 4 Hz
  game feel instant.
- **Gauge chrome is rendered once** by a ViewComponent carrying `data-` attributes; only values
  stream. `op.panel` supplies it.
- **Every projection carries its `run_id`, and the client watches exactly one.** Nothing stops a
  second `bin/match_runner` broadcasting onto the same stream — `Procfile.dev` already starts one,
  so `bin/dev` plus a manual runner is two. Only one can hold the `match.commands` partition, so
  the other stays cold at ambient with every lever at its default, says nothing while
  `unchanged_from?` skips it, and then lands a periodic **full** view that replaces the panel
  wholesale. A run changes legitimately on a reset, which sets `supersedes`, and on a runner
  restart, which cannot — so the client adopts an unfamiliar run only when it supersedes the one
  being watched or when that one has gone quiet for `FOREIGN_RUN_GRACE_MS`. Otherwise it drops
  the views and shows **two runners**.

## Kafka, as actually wired

`CommandProducer` (web) → `match.commands` keyed by `match_id` → `CommandConsumer#drain` at the
runner's tick barrier. Verified end to end: both records of a two-command burst landed on **one
partition** in order, and the runner applied them within a tick.

- **`Rdkafka` comes from `karafka-rdkafka` alone; never add `gem "rdkafka"`.** Both gems define
  `Rdkafka`, and `karafka-core` monkey-patches `Rdkafka::Bindings` expecting
  `RD_KAFKA_RESP_ERR__FATAL`, which only the karafka fork defines. With the other gem loaded, the
  patched error callback raises `NameError` on librdkafka's poll thread, so **any broker error
  takes the process down** — latent whenever the broker is healthy. To check which gem loads,
  `$LOADED_FEATURES.grep(/\/rdkafka\.rb$/)` after booting; with Redpanda stopped, a produce and
  a drain must log connection errors and keep running.
- **Every client starts from `KafkaConnection.settings`.** It carries `bootstrap.servers` and,
  when `KAFKA_API_KEY` and `KAFKA_API_SECRET` are set, SASL/PLAIN over TLS. A client that builds
  its own broker settings connects locally and fails against Confluent Cloud.
- **Build clients lazily, never in an initializer.** An initializer opens a broker connection
  inside `assets:precompile`, `rails console` and the test suite. `CommandProducer.instance` is
  memoised **per process id** because rdkafka handles are not fork-safe — one created before
  Puma forks is inherited broken, and the failure is silent.
- **Never `wait` on the delivery handle in a request.** That turns a 202 into a broker round
  trip inside the request cycle, which is the thing the 202 exists to avoid.
- **`auto.offset.reset` must be `latest`** while the dev match is rebuilt from a fixed seed at
  boot; `earliest` replays a week of stale commands into a cold engine on every restart.
- **`poll_batch_nb` returns errors inline** in the same array as messages. Not filtering them
  means calling `#payload` on an exception.
- **Runner-addressed commands ride the same topic** (`reset_match`, `resync`) so they stay
  ordered against the lever commands. A side channel could not promise that, and the web
  process has no other way to reach the runner.

## Testing

Specs here require `rails_helper`, not `spec_helper` — see [`../spec/CLAUDE.md`](../spec/CLAUDE.md).
Never make `spec_helper` boot Rails. Request specs stub `CommandProducer.instance`: a spec that
needs a broker running is a spec nobody runs.
