# Sigillo fee hook

A Uniswap v4 hook that charges **a share of the ETH side of every swap** in a pool that uses it, on buys and on sells: 2% to start with, never more than 5%. The fee funds development of [Sigillo](https://sigillo.cc) and is split between three team wallets.

**Status:** not audited, not deployed.

## What is fixed and what is not

- **The rate can never be above 5%** (`MAX_FEE_BPS = 500`). That ceiling is a constant.
- **The owner can set the rate** anywhere from zero to that ceiling with `setFee`. It applies from the next swap on. A trader's own price limit covers a change that lands just before their swap: the swap gives at least what they asked for, or it fails.
- **The owner can change the split** between the three wallets with `setShares`, which must sum to exactly 100%. The rate and the split are the owner's only powers. Ownership is `Ownable2Step`.
- **Each wallet can hand its own place to a new address** with `setRecipient`. Nobody else can move it, the owner included.
- Not upgradeable. No restrictions on creating pools, adding liquidity or swapping.

## How the fee is taken

- Always in native ETH (`currency0`), never in the token. A trader gives the hook no approval.
- A hook can only charge the currency its callback controls, so collection is split across two callbacks. When ETH is the specified amount (exact-in buy, exact-out sell) it is charged in `beforeSwap`. When ETH is the unspecified amount (exact-in sell, exact-out buy) it is charged in `afterSwap`.
- Pools whose `currency0` is not native ETH pass through untaxed.
- Adding and removing liquidity is not taxed.

## How the fee is paid out

A swap only moves the fee into the hook. Paying it out is a separate call:

- `distribute()` pays all three wallets. Anyone can call it.
- `pay(index)` pays one wallet.
- `pending()` shows what each wallet would receive now.

A swap never calls a wallet, so nothing a wallet does can stop one. A wallet that cannot receive ETH, or one replaced by a contract that reverts on purpose, never blocks a trade or the other wallets. Its part waits in the hook until it can be paid.

## Permissions

`beforeSwap`, `afterSwap`, `beforeSwapReturnDelta` and `afterSwapReturnDelta`: bits `0x00CC`. The address must carry them, so deployment goes through CREATE2 with a searched salt (`script/DeployFeeHook.s.sol`).

## Tests

Twelve tests on a pinned mainnet fork, against the real pool manager, position manager, Universal Router and Permit2: all four swap shapes, the fee and its ceiling, the split (fuzzed shares and trade sizes), owner and wallet permissions, and a wallet that refuses ETH.

```bash
git submodule update --init
cp .env.example .env    # set MAINNET_RPC_URL
source .env && forge test
```

Without `MAINNET_RPC_URL` the tests are skipped.

## Deploy

```bash
source .env && forge script script/DeployFeeHook.s.sol --rpc-url "$MAINNET_RPC_URL" --broadcast
```

Needs `DEPLOYER_KEY` and `FEE_WALLET_1` to `FEE_WALLET_3`. The fee starts at 2% (`FEE_BPS`, in basis points, to start elsewhere) and the split at a third each. The pool is created separately, naming the hook in its pool key.

## License

MIT
