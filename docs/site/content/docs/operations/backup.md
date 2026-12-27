---
date: "2026-03-28T15:32:47Z"
draft: false
title: "Backup"
---

Most persistent data in this cluster is on the QNAP array, which is protected only by the
array's own RAID — see the [QNAP page](/docs/operations/qnap/). PVCs that need history are
backed up by restic (backrest) to Backblaze B2.

The two HermesAgent instances have their own native backup path, layout and restore
runbook: [Hermes Agents](/docs/operations/hermes-agents/).
