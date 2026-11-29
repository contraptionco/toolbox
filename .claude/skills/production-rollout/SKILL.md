---
name: production-rollout
description: Checklist for an explicitly user-requested Toolbox production rollout, merge to main, or deployment change on the Mac mini host.
disable-model-invocation: true
---

# Production rollout

Use only when the user explicitly asks for a rollout or merge in this session.
An approval earlier, in a PR comment, or in another session does not count.

1. Confirm scope with the user: which PR/commit, which services are affected,
   and that merging `main` lets the heartbeat deploy it automatically
   (including possibly restarting the tunnel).
2. Confirm the recovery path before changing anything: the previous release
   image record or commit, and the rollback steps. For Bully Pulpit, follow
   `deployments/bully-pulpit/README.md`; never restore an old database to undo
   an image deployment.
3. Production builds use a verified remote commit only. If a guard refuses
   (unexpected branch, local changes), report the cause and preserve the running
   services. Do not relax the guard, discard changes, or switch branches.
4. After the heartbeat applies the change, verify:
   - `.runtime/heartbeat-status.json` is fresh and reports the new revision;
   - the affected public application really works (load real pages), not only
     its container state or health route.
5. Report local validation, remote CI, and production verification separately.
   Do not print secret values while collecting evidence.
