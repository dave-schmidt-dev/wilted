# Offline pilot controls

This runbook describes an offline evaluation only. The fixed evaluator has no input flags and reads
only its adjacent inert template. It does not read the environment, make network requests, start
subprocesses, or provision, deploy, spend, or authorize live activity.

Run `python3 -B Server/deploy.py` or `make pilot-dry-run`. Both commands evaluate the single
built-in synthetic inventory. A passing simulation means only that the fixed example matches its
controls. It always reports the live pilot as blocked.

`pilot-template.json` is inert. It describes a private Cloud Run API and one Cloud Run Jobs worker
on `linux/amd64`, with one task and concurrency one. Its authenticated hourly poll schedule is
disabled. Cloud Storage is private with uniform access, public access prevention, and generation
checks. The template also sets a 20-minute lifetime, two total attempts, API-only media transfer,
and explicit shutdown controls, including stopping admission on a budget or recovery fault. The
base image pin is the build base only. The built worker image digest is missing and required before
real operation. No services or resources are wired by this template or evaluator. The template
contains no project identity, credentials, endpoint, account, or deploy payload.

## Live-pilot blockers

The documented independent proof of a ten US dollar aggregate gross cost ceiling is missing. It
must be established before any pilot and include storage, API egress, builds, compute, speech,
labeling, retries, overruns, and aftermath. Per-service caps, alerts, and credits do not establish
this aggregate ceiling. The template and simulation are not proof, and this evaluator cannot
consume or accept proof.

The built worker image digest and old-binary copied-store downgrade proof are missing. Both are
required before real operation. Owner approval is also required before a live pilot. The simulation
cannot satisfy any start gate. No prices or live service capabilities are asserted here.

## Future live acceptance

A real iPhone cellular check is a future acceptance step inside an already approved pilot. Its
result does not authorize a new pilot or broader rollout.

## Stop and recovery

If a separately authorized pilot fails, hits a budget fault or recovery fault, or is stopped, stop
admission immediately and keep outstanding work fenced. Disable the scheduler and drain in-flight
work. Preserve both the Mac and service-side stores. Keep the private return channel available
until the Mac reconciles and acknowledges the transfer. If return is interrupted, retain both
stores, the media cache, and receipts while retrying the return. Verify the media cache and
receipts, then shut down ingress. Reconcile completed and pending state into the Mac before
retrying preparation or cleanup. Cleanup is owner-only. Preserve the Mac's Local mode as the safe
operating state.

The template records every shutdown control for review. It does not perform these actions.
Simulation uses Linux emulation and deterministic labels, with in-memory playback. It says nothing
about live provider quality, billing, CPU use, or physical-device behavior.
