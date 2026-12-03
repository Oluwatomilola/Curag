# Curag

**Onchain mandates for curated Uniswap v4 liquidity, enforced by the hook.**

Curag lets Uniswap v4 LPs delegate rebalancing to a curator within limits they set and can revoke onchain. A mandate belongs to a pool and a stable Curag position ID. The ID survives changes to the underlying tick range. A mandate can also enforce a minimum resulting liquidity amount, a spot-price band, and a curator cooldown.

- **Demo video:** [link to your video]
- **Hookathon:** Uniswap Hook Incubator, UHI11

## Partner Integrations

**No partner integrations.**

Curag is built only on Uniswap v4 (PoolManager, hooks and Universal Router). The open-source libraries it uses are listed under [Credits](#credits).

## The problem

LPs who want active management usually have two options. They can rebalance positions themselves, or hand control to a manager or vault. A manager often gets full control over range, size and timing. The LP's limits sit offchain, so the LP has to trust the manager to respect them.

For example, a DAO treasury that hires a liquidity manager has no onchain way to say "rebalance, but only inside this range, never narrower than this, and not more than once a day."

## How Curag compares

| | Manage it yourself | Managed LP vault | Curag |
| --- | --- | --- | --- |
| Who rebalances | The LP | The vault's manager | A curator the LP chooses |
| Whose limits | None needed | One strategy shared by depositors | The LP's own mandate, per position |
| How limits hold | Not applicable | Trust in the manager and vault rules | The v4 hook reverts any action outside the mandate |
| How to stop it | Stop doing the work | Withdraw from the vault | Revoke the curator and keep the position |

## How it works

Each position has a mandate set by its owner:

| Limit | Field | Effect |
| --- | --- | --- |
| Tick range | `minTick`, `maxTick` | A curator's new range must stay inside these bounds |
| Minimum width | `minWidth` | A curator can't choose a range narrower than this |
| Liquidity floor | `minRebalanceLiquidity` | A rebalance must end with at least this much liquidity |
| Price band | `minSqrtPriceX96`, `maxSqrtPriceX96` | A curator can only rebalance while the spot price is inside the band |
| Cooldown | `rebalanceCooldown` | Minimum time between curator rebalances |
| Curator | `curator` | `revokeCurator` sets it to zero. The owner keeps full access |

Every liquidity change goes through `CuragPositionManager`, which records who is acting. `CuragHook` then checks that action inside the v4 callbacks:

1. `beforeAddLiquidity` and `beforeRemoveLiquidity` reject any caller other than the PoolManager (`OnlyPoolManager`) and any liquidity change that doesn't come through Curag's manager (`OnlyCuragManager`).
2. The hook looks up the mandate using the Curag position ID, which the manager passes as the v4 position `salt`.
3. The owner can act freely. A curator can only act during a rebalance, and only into a range the mandate allows (`RangeOutsideMandate`). A revoked curator or anyone else is rejected (`UnauthorizedAction`).
4. The manager enforces the liquidity floor (`InsufficientReinvestment`), price band (`PriceOutsideMandate`) and cooldown (`RebalanceCooldown`) before the rebalance runs.

A failed check reverts the whole transaction, so the position stays as it was.

Curag enables only two hook callbacks, `beforeAddLiquidity` and `beforeRemoveLiquidity`. It has no swap callbacks, no dynamic fee and no upgradeable proxy. Swaps use the normal v4 curve with empty hook data.

## Contracts

| Contract | Responsibility |
| --- | --- |
| `src/CuragHook.sol` | Stores position-specific mandates, authorizes actors, and checks a curator's target ticks in the v4 callbacks. |
| `src/CuragPositionManager.sol` | Holds core liquidity positions and authenticates the actor while calling PoolManager. Opens, rebalances, collects fees, and closes positions. |
| `src/CuragHookFactory.sol` | Deploys the hook at a CREATE2 address whose low bits encode the two liquidity callbacks. |
| `src/DemoToken.sol` | Supplies the two fixed-supply ERC-20 demo tokens. |
| Uniswap v4 PoolManager | The local script deploys Uniswap's published PoolManager bytecode. The testnet script uses Uniswap's existing Unichain Sepolia deployment. |

The manager removes the old range and adds the new range during a single `PoolManager.unlock`. It calculates the largest new liquidity position funded by the old position's principal, and pays any leftover tokens and earned fees directly to the LP-selected payout recipient. Rebalances use the current token inventory and perform no internal swap, so some target ranges are infeasible for one-sided inventory. The manager verifies the exact active unlock operation, clears a closed mandate, and returns no normal-flow token balance to itself.

The prototype supports standard ERC-20 pairs with a static fee. Liquidity changes for these pools go through Curag's manager. The hook address miner skips the `0x91` address prefix identified in Uniswap Labs' routing rules. Pool discovery and route selection in the hosted Uniswap interface still depend on its eligibility, indexing, and quotable liquidity. [Uniswap routing rules](https://support.uniswap.org/hc/en-us/articles/48291859140621-Routing-for-hooked-pools)

## Run the seeded demo

Install Node.js 20.19 or 22.12 and later. From the project directory:

```sh
npm ci
npm run chain
```

Keep Anvil running. In a second terminal, build the contracts, deploy and seed the pool, then start the frontend:

```sh
npm run build:contracts
npm run deploy:local
npm run dev
```

Open `http://127.0.0.1:4173/` on the machine running Vite. The deployment creates two funded local LP positions and writes the frontend manifest to `frontend/public/deployment.json`. The browser uses Anvil's unlocked demo accounts through a loopback RPC proxy.

1. Click **Curator rebalance** for Alice. The proposed 900-tick range clears her 600-tick minimum.
2. Try the same proposal for Bob. His 1,200-tick minimum blocks it and his original position remains.
3. Click **Swap via Universal Router**. A demo token trade executes with empty hook data.
4. Revoke Alice's curator, adjust the proposed range, and retry. The hook rejects the former curator. Alice can still exit.
5. Edit Bob's mandate and try another range.

To reset the demo, restart Anvil and run `npm run deploy:local` again.

## Tests

```sh
npm test
npm run coverage
npm run test:frontend
npm run build:frontend
```

Start the demo chain and Vite before running the Playwright test. Playwright uses `CHROMIUM_PATH`, an installed Linux Chromium at `/usr/bin/chromium`, or its bundled browser. Install the bundled browser with `npx playwright install chromium` when needed. The browser test takes an Anvil snapshot and restores it afterward.

| Scope | Lines | Branches |
| --- | ---: | ---: |
| CuragHook | 100% | 94.44% |
| CuragPositionManager | 98.48% | 90.00% |
| Full first-party Solidity suite | 99.05% | 91.67% |

The suite has 25 tests, including two fuzz tests with 128 runs each (256 fuzz cases). Cases cover wrong actors, revocation, pool isolation, fee collection, failed approvals, rollback, price bands, cooldowns, payout recipients, closed-mandate cleanup, rounding, and one-sided liquidity. The coverage command requires at least 90% line and applicable branch coverage per first-party contract and writes the detailed report to `lcov.info`.

## Optional: Unichain Sepolia deployment

Testnet deployment isn't required to run the demo. The deployment script supports chain ID 1301 and reuses the network's official PoolManager, Permit2, and Universal Router 2.1.2. Supply a funded testnet-only signer via a private file outside the repository. `CURAG_CURATOR` is required and must be a nonzero testnet account to seed a delegated demo. The testnet script seeds both sample positions under the deployer with distinct nonces and mandates.

```sh
npm run build:contracts
CURAG_SEPOLIA_KEY_FILE=/path/to/testnet-key CURAG_CURATOR=0xYourCuratorAddress npm run deploy:testnet
```

The public RPC defaults to `https://sepolia.unichain.org`. Override it with `CURAG_SEPOLIA_RPC` if needed. If the signer has zero test ETH, the script stops before broadcasting. [Network addresses](https://developers.uniswap.org/docs/unichain/technical-information/contract-addresses) · [Testnet faucets](https://developers.uniswap.org/docs/unichain/tools/faucets)

For a local fork of Unichain Sepolia, start an Anvil fork on port 8546 and deploy Curag into it:

```sh
npx anvil --host 127.0.0.1 --port 8546 --chain-id 31337 --fork-url https://sepolia.unichain.org
```

In separate terminals:

```sh
CURAG_LOCAL_RPC=http://127.0.0.1:8546 CURAG_MANIFEST_PATH=frontend/public/fork-deployment.json npm run deploy:fork
CURAG_LOCAL_RPC=http://127.0.0.1:8546 VITE_CURAG_MANIFEST=/fork-deployment.json npm run dev -- --port 4174
CURAG_LOCAL_RPC=http://127.0.0.1:8546 CURAG_FRONTEND_URL=http://127.0.0.1:4174 npm run test:frontend
```

Universal Router 2.1.2's single-hop swap adds a per-hop price field. The manifest tells the frontend which ABI layout to use. Both modes set a minimum output for the swap. [Uniswap single-hop swap guide](https://developers.uniswap.org/docs/sdks/v4/guides/swapping/single-hop-swapping)

## Credits

Curag's contracts, deployment scripts, tests and frontend were written for this Hookathon. They use these open-source libraries without changes:

- [Uniswap v4-core](https://github.com/Uniswap/v4-core): PoolManager, hook interfaces, `Hooks`, `TickMath`, `StateLibrary` and core types
- [Uniswap v4-periphery](https://github.com/Uniswap/v4-periphery): `LiquidityAmounts`
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts): `ERC20`, `SafeERC20`, `ReentrancyGuard`
- [forge-std](https://github.com/foundry-rs/forge-std) and [Foundry](https://github.com/foundry-rs/foundry): testing, coverage and local chain (Anvil)
