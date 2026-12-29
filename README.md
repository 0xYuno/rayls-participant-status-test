# Rayls Private Network Hub: does "active status" actually gate messages?

Independent, reproducible test of one specific claim made about Rayls in a third-party
article on permissioned EVM networks for banks:

> "A Private Network Operator approves participating institutions and registers their
> roles and status on the hub. Only participants with an active status can transact
> through the network."

This repository is **not** affiliated with Rayls / raylsnetwork and is not part of the
`rayls-sovereign-contracts` repository. It adds one new Foundry test file and runs it
against the real, unmodified contracts from that repository at a pinned commit.

## What was tested

The real `ParticipantStorageV1`, `ParticipantCoreV1` and `MessageSender` contracts from
`raylsnetwork/rayls-sovereign-contracts` (commit `ed8863885c8ed5d5d317d47a34c063907192687a`,
2026-10-15, Apache-2.0) were deployed as a Private Network Hub would deploy them (behind
UUPS proxies, wired to a `RaylsAccessManagerV1`), and driven only through their own
public, access-controlled entry points:

- `addParticipant` / `updateStatus` (both gated to the Hub operator's own
  `RaylsAccessManagerV1` admin — nobody else can register a participant or change its
  status)
- `validateParticipantStatus` / `validateMessageParticipants` — the exact functions
  `MessageSender.prepareMessage()` calls on every outbound message, before `EndpointV1.send()`
  will do anything else
- `MessageSender.prepareMessage()` itself, called the way `EndpointV1.send()` calls it

Ten tests, grouped around four questions:

| # | Question | Result |
|---|----------|--------|
| 1 | What status does a newly registered participant start at? | `Status.NEW`, not `ACTIVE` |
| 2 | Does `validateParticipantStatus` reject a registered-but-not-active participant? | Yes — reverts `"ParticipantCore: Participant not in an active status"` |
| 3 | Does it reject a chain ID that was never registered at all? | Yes — reverts `"ParticipantCore: Participant not registered"` (a different, more specific reason) |
| 4 | Does calling `updateStatus(..., ACTIVE)` make the same check pass? | Yes |
| 5 | Does freezing an already-active participant bring the rejection straight back? | Yes — `FROZEN` reverts with the same "not in an active status" reason |
| 6 | Can an address other than the Hub's access-manager admin register a participant or change a status? | No — reverts `RaylsAccessManaged__Unauthorized` |
| 7 | Does `MessageSender.prepareMessage()` (the real call path `EndpointV1.send()` uses) actually stop a message to a non-active destination? | Yes |
| 8 | Does it also stop a message *from* a non-active origin? | Yes — the check is symmetric, both ends must be active |
| 9 | Does `prepareMessage()` succeed once both ends are active? | Yes |

Full command output is in [`results/forge-participant-status.log`](results/forge-participant-status.log):
**10 passed, 0 failed, 0 skipped.**

## One detail the article's sentence doesn't mention

While building test #8/#9, the test also surfaced that `validateMessageParticipants`
skips the active-status check entirely when the **origin** chain ID equals the Hub's own
chain ID (`if (originChainId == endpoint.getPrivateHubId()) return;` and the same for the
destination). In other words, the check applies between participant chains; messages that
originate from or are addressed to the Hub itself are not run through it. This is simply
how the function reads in the source; this repository does not claim it is a flaw, only
that it is a condition the article's one-line summary does not capture.

## Versions

| Component | Version |
|---|---|
| `rayls-sovereign-contracts` | commit `ed8863885c8ed5d5d317d47a34c063907192687a` (2026-10-15), Apache-2.0 |
| Foundry (`forge`) | 1.7.1 (`4072e48705af9d93e3c0f6e29e93b5e9a40caed8`) |
| Solidity compiler | 0.8.24 (static Linux binary from the official solc releases) |

## Limitations

- This tests the status-gate logic in `ParticipantStorageV1` / `ParticipantCoreV1` /
  `MessageSender` as it exists in the Hub's own contracts. It does not deploy the full
  multi-chain topology (separate participant-chain privacy nodes, `ParticipantStorageReplicaV1`
  sync, the LayerZero-style cross-chain relay). The replica contract that a participant
  chain's own node consults locally was not deployed or tested here.
- No attempt was made to bypass, forge, or spoof participant registration or status. Every
  test either calls the gated functions as the authorized Hub-operator account would, or
  confirms that an unauthorized account is rejected by the access manager. Nothing here
  demonstrates or claims a vulnerability.
- This is a fresh, independent test file, not a reused test from any earlier article or
  repository. It does not overlap with `rayls-enygma-test` (which covers Enygma privacy
  circuits and `AuditManagerV1`) or the `teleportToPublicChain` bridge-gate audit from a
  separate article.
- Gas numbers in the log reflect Foundry's test harness (proxy deployment, `vm.prank`,
  etc.), not a real network's gas costs.

## Steps to reproduce

### Option A — GitHub Actions (no local setup, works from a phone browser)

1. Open this repository on GitHub.
2. Go to the **Actions** tab → **Reproduce Rayls Hub participant-status test** → **Run workflow**.
3. Once it finishes, open the run and download the `forge-participant-status-log` artifact,
   or expand the **Run the test** step to read the output directly.

### Option B — locally, with Foundry installed

Run from the root of this repository (Git, Node.js 22 and Foundry 1.7.1 needed):

```bash
git clone https://github.com/raylsnetwork/rayls-sovereign-contracts.git
git -C rayls-sovereign-contracts checkout ed8863885c8ed5d5d317d47a34c063907192687a
git -C rayls-sovereign-contracts submodule update --init --recursive
mkdir -p rayls-sovereign-contracts/src/test/unit/independent-test
cp test/RaylsHub_ParticipantStatusGate.t.sol rayls-sovereign-contracts/src/test/unit/independent-test/
cd rayls-sovereign-contracts
npm ci --ignore-scripts
forge test --match-path "src/test/unit/independent-test/RaylsHub_ParticipantStatusGate.t.sol" -vv
```

## License

The test file in this repository is provided under the MIT license. `rayls-sovereign-contracts`
itself is Apache-2.0 licensed by Rayls; this repository does not redistribute its source,
only a GitHub Actions workflow that checks it out at a pinned commit.
