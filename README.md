# Curag

Curag lets Uniswap v4 LPs delegate rebalancing to a curator within limits they set and can revoke onchain. A mandate belongs to a pool and stable Curag position ID. The ID survives changes to the underlying tick range. It can enforce a minimum resulting liquidity amount, a spot-price band, and a curator cooldown.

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

## Contracts

| Contract | Responsibility |
| --- | --- |
| `src/CuragHook.sol` | Stores position-specific mandates, authorizes actors, and checks a curator's target ticks in the v4 callbacks. |
| `src/CuragPositionManager.sol` | Holds core liquidity positions and authenticates the actor while calling PoolManager. Opens, rebalances, collects fees, and closes positions. |
| `src/CuragHookFactory.sol` | Deploys the hook at a CREATE2 address whose low bits encode the two liquidity callbacks. |
| `src/DemoToken.sol` | Supplies the two fixed-supply ERC-20 demo tokens. |
| Uniswap v4 PoolManager | The local script deploys Uniswap's published PoolManager bytecode. The testnet script uses Uniswap's existing Unichain Sepolia deployment. |

The manager removes the old range and adds the new range during a single `PoolManager.unlock`. It calculates the largest new liquidity position funded by the old position's principal, and pays any leftover tokens and earned fees directly to the LP-selected payout recipient. Rebalances use the current token inventory and perform no internal swap. Some target ranges are infeasible for one-sided inventory. The manager verifies the exact active unlock operation, clears a closed mandate, and returns no normal-flow token balance to itself.

The prototype supports standard ERC-20 pairs with a static fee. Liquidity changes for these pools go through Curag's manager. The standard Uniswap swap path uses the normal v4 curve and empty hook data. Curag has no upgradeable proxy, swap callbacks, or dynamic fee flag. The miner skips the `0x91` address prefix identified in Uniswap Labs' routing rules. Pool discovery and route selection still depend on the hosted interface's eligibility, indexing, and quotable liquidity. [Uniswap routing rules](https://support.uniswap.org/hc/en-us/articles/48291859140621-Routing-for-hooked-pools)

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

The suite consists of 25 tests, including 256 fuzz cases. Cases cover wrong actors, revocation, pool isolation, fee collection, failed approvals, rollback, price bands, cooldowns, payout recipients, closed-mandate cleanup, rounding, and one-sided liquidity. The coverage command requires at least 90% line and applicable branch coverage per first-party contract. The coverage command writes the detailed report to `lcov.info`.

## Unichain Sepolia

The deployment script supports chain ID 1301 and reuses the network's official PoolManager, Permit2, and Universal Router 2.1.2. Supply a funded testnet-only signer via a private file outside the repository. `CURAG_CURATOR` is required and must be a nonzero testnet account to seed a delegated demo. The testnet script seeds both sample positions under the deployer with distinct nonces and mandates.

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
