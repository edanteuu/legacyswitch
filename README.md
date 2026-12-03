# LegacySwitch

**A dead-man's-switch vault: if you stop proving you're alive, your savings release themselves to your family.**

Built for the Reactive Omni Buildathon — *Set It and Forget It* track. Solo entry. Fully testnet (Reactive Lasna + Base Sepolia).

## The problem

Self-custody has a silent failure mode: if an owner loses their keys, is incapacitated, or dies, their savings are locked forever. The family cannot recover them, and no one can act — there is no executor, no probate for a private key. Millions of holders carry this risk and mostly ignore it because every existing fix (multisigs with co-signers, timelocks, trusted third parties) demands coordination or trust up front.

LegacySwitch removes the coordination: the owner deposits once, picks a beneficiary and a silence window, and then simply keeps using the vault. Every heartbeat, deposit, or withdrawal proves liveness and resets the countdown. If the owner goes silent past the window, the vault pays the beneficiary automatically. While alive, the owner can withdraw everything at any time — the switch never locks the owner in.

## How it works

Two contracts, one loop, no off-chain keeper:

1. **LegacyVault** (Base Sepolia) holds the savings. `deposit()`, `heartbeat()`, and `withdraw()` emit events. The beneficiary is **immutable** — fixed at creation, so even a later-compromised owner key cannot redirect the payout.
2. **LegacySwitchRC** (Reactive Lasna) subscribes to the vault's activity events (filtered to the owner by topic, so stranger activity is never even charged) and to Lasna **Cron ticks** (`Cron100` in demo mode, `Cron1000` in production). Each activity event updates `lastHeartbeat`. Each tick compares `block.timestamp` against `lastHeartbeat + windowSeconds`; the first tick past the deadline requests a `release(address)` callback exactly once.
3. The callback lands on the vault through the Reactive proxy, authenticated by both callback guards, and the savings move to the beneficiary. Release is **idempotent** — duplicate delivery is a safe no-op, and `repokeRelease()` lets the owner re-request if a delivery is ever lost.

Safety details that matter on a live network:

- **Timestamps only, never block numbers** (Base Sepolia produces ~200 ms blocks).
- `react()` **never reverts as a filter** — reverted reactions are still billed; malformed logs are ignored by length/opCode checks instead.
- Callback fees draw on **proxy reserves** (`depositTo`), never on savings; the vault's `feeBuffer()` is strictly separate from `savingsBalance`.
- **Pause actually stops billing**: `pause()` unsubscribes everything; `resume()` settles debt first (any debt > 0 halts execution), then re-subscribes.
- An unwired RC subscribes to nothing, so it costs nothing until `setVault()` arms it.

```mermaid
flowchart LR
    subgraph Base["Base Sepolia (84532)"]
        V["LegacyVault<br/>deposit · heartbeat · withdraw<br/>release (callback)"]
        P["Callback proxy<br/>0x476F…3585"]
        B["Beneficiary"]
    end
    subgraph Lasna["Reactive Lasna (5318007)"]
        RC["LegacySwitchRC<br/>lastHeartbeat · window · state"]
        C["Cron100 / Cron1000 ticks<br/>legacy system 0x0000…fffFfF"]
    end
    V -- "Heartbeat / Deposited / Withdrawn" --> RC
    C -- "tick" --> RC
    RC -- "requestCallbackV_1_0<br/>release(address)" --> P
    P -- "release" --> V
    V -- "savings" --> B
```

## Contracts

| Contract | Network | Address | Explorer |
|----------|---------|---------|----------|
| LegacySwitchRC | Reactive Lasna (5318007) | TBD (deploy pending) | [Reactscan](https://lasna.reactscan.net) |
| LegacyVault | Base Sepolia (84532) | TBD (deploy pending) | [BaseScan](https://sepolia.basescan.org) |

Both contracts will be Sourcify-verified at deployment. Source: [`src/LegacySwitchRC.sol`](src/LegacySwitchRC.sol), [`src/LegacyVault.sol`](src/LegacyVault.sol). Tests: [`test/LegacySwitch.t.sol`](test/LegacySwitch.t.sol) (14 tests: guards, heartbeat reset, single-callback release, pause/resume, debt cover, malformed logs, real Cron topics).

Dashboard: [`dashboard/index.html`](dashboard/index.html) — a single self-contained page (no CDN, no keys) that reads both public RPCs and shows the live countdown, savings, beneficiary balance, and the merged event loop with explorer links.

## Loop proof

Filled with real transaction hashes after deployment (generated with [`dashboard/proof_table.py`](dashboard/proof_table.py)):

| # | Loop | Origin event (Base Sepolia) | Reactive tx (Lasna) | Callback (Base Sepolia) |
|---|------|------------------------------|---------------------|--------------------------|
| 1 | Heartbeat resets countdown | TBD | TBD | — (none, by design) |
| 2 | Silence past window releases savings | TBD | TBD | TBD |
| 3 | Pause blocks release past deadline, resume releases | TBD | TBD | TBD |

## Deploy runbook

Prerequisites: Foundry 1.10.x, a testnet deployer wallet funded with ~0.16 Base Sepolia ETH (faucet) — the lREACT swap must happen **before** deploying the RC, because the Lasna deploy is paid in lREACT.

```bash
export PATH="$HOME/.foundry/bin:$PATH"
cd build-legacyswitch
AGENT=<deployer address>
LASNA=https://lasna-rpc.rnk.dev/
BASE=https://sepolia.base.org

# 1. Swap Base Sepolia ETH -> lREACT (1 ETH = 100 lREACT)
cast send 0x2afaFD298b23b62760711756088F75B7409f5967 "request(address)" $AGENT \
  --value 0.1ether --rpc-url $BASE --private-key "$AGENT_TESTNET_PRIVATE_KEY"
cast balance $AGENT --rpc-url $LASNA   # expect 10 ether (lREACT)

# 2. Deploy the reactive contract on Lasna (demo: 180 s window, Cron100)
BENEFICIARY=<beneficiary address> WINDOW_SECONDS=180 DEMO_MODE=true \
  RC_INITIAL_FUND_WEI=1000000000000000000 \
  forge script script/DeployRC.s.sol --rpc-url $LASNA --broadcast \
  --private-key "$AGENT_TESTNET_PRIVATE_KEY"

# 3. Deploy the vault on Base Sepolia (owner = deployer for the demo)
RC_ADDRESS=<RC from step 2> BENEFICIARY=<beneficiary address> \
  forge script script/DeployVault.s.sol --rpc-url $BASE --broadcast \
  --private-key "$AGENT_TESTNET_PRIVATE_KEY"

# 4. Wire + fund both sides
RC_ADDRESS=<RC> VAULT_ADDRESS=<vault from step 3> COVER_DEBT_WEI=1000000000000000000 \
  forge script script/Configure.s.sol --rpc-url $LASNA --broadcast \
  --private-key "$AGENT_TESTNET_PRIVATE_KEY"
cast send 0x8888888888888888888888888888888888888888 "depositTo(address)" <RC> \
  --value 1ether --rpc-url $LASNA --private-key "$AGENT_TESTNET_PRIVATE_KEY"
cast send 0x476F44b11F5C942c58f4c8E3d0300E5710743585 "depositTo(address)" <VAULT> \
  --value 0.03ether --rpc-url $BASE --private-key "$AGENT_TESTNET_PRIVATE_KEY"

# 5. Run the loop: deposit + heartbeat on Base Sepolia, watch Lasna react,
#    then stay silent past the window and capture origin -> reactive ->
#    callback hashes for the proof table above.
```

Production mode: deploy with `DEMO_MODE=false` (Cron1000, ~17 min ticks, ≈1.44 REACT/day at current fees) and a window in days. Demo mode (Cron100) costs ≈13 REACT/day — bursts only, `pause()` between loops. Cost figures from Reactive MCP `estimate_cost` at live fee parameters; re-measure `react()` gas after deploy and keep reserves topped up — any debt > 0 halts execution.

## How this maps to the judging criteria

- **Execution** — the full loop runs on-chain with no off-chain component: origin events on Base Sepolia, reactions on Lasna, callback back on Base Sepolia. The proof table above links every leg; the dashboard shows it live.
- **Integration** — the reactive contract is the product, not an add-on: it owns the liveness state machine (heartbeat tracking, silence detection on Cron ticks, exactly-once release, pause/resume with debt settlement). Remove it and nothing releases.
- **Usefulness** — inheritance and lost-access protection is a real, unsolved-feeling problem for ordinary holders, and this is the purest "set it and forget it" shape in the track: deposit once, live your life, the switch watches.
- **Craft** — 14 Foundry tests, both contracts pass Reactive MCP `check_rc_source`, Sourcify verification at deploy, a zero-dependency live dashboard, and this runbook.

## Local development

```bash
export PATH="$HOME/.foundry/bin:$PATH"
forge build
forge test
```

Solidity 0.8.29, `reactive-lib-omni` v0.1.0, forge-std v1.17.0 (vendored under `lib/`).

## License

MIT. See SPDX headers in source files.
