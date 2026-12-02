# 0039. Talos nodes use the x86-64-v3 CPU type

**Status:** Accepted (2026-12-01)

## Context

Prod's VMs had CPU type `x86-64-v2-AES`, which hides AVX and AVX2 from the
guest. Ollama's embedding model then ran at about 23 tokens/s: three batches
of 16 chunks took 4.5 to 6.5 minutes each, hours for the whole ingest
([0038](0038-directive-copilot-ingest-by-hand.md)). The pod started 4 threads
under a 2 CPU limit. The Proxmox host has AVX2.

## Decision

**The `talos-node` module sets CPU type `x86-64-v3`, and Ollama's CPU limit is
4**, one per node core.

Rejected:

- **`host`**: passes every host feature through, so a different host changes
  what the guests see.
- **Only the CPU limit**: no node restarts, but leaves AVX2 hidden.

## Consequences

- A prod node can run only on a host with the x86-64-v3 features.
- The type applies when a VM is shut down and started again
  ([Resize a node](../runbooks/playbooks-and-terraform.md#resize-a-node)).
- During an ingest Ollama may use every core of its node.
- Measured on 2026-12-01: a batch of 16 chunks took 274 to 381 s before and
  about 9 s after, and the whole ingest of 609 chunks took 6 min 1 s instead
  of an estimated 3 to 4 hours. Both changes were applied together, so the
  share of each is not known.

## Related

Prod's nodes come from [0021](0021-talos-prod-via-terraform-provider.md). The
dev, NFS and Vault VMs keep `x86-64-v2-AES`.
