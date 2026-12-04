# Sigillo fee hook

A Uniswap v4 hook that charges **2% of the ETH side of every swap** in a pool that uses it, on buys and on sells. The fee funds development of [Sigillo ZK](https://sigillo.cc) and is split between three team wallets.

**Status:** not audited, not deployed.

## What is fixed and what is not

- **The rate is a constant** (`FEE_BPS = 200`). Nobody can change what traders pay.
- **The owner can change the split** between the three wallets with `setShares`, which must sum to exactly 100%. That is the owner's only power. Ownership is `Ownable2Step`.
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

A wallet that cannot receive ETH never blocks a trade or the other wallets. Its part waits in the hook until it can be paid.

## Permissions

`beforeSwap`, `afterSwap`, `beforeSwapReturnDelta` and `afterSwapReturnDelta`: bits `0x00CC`. The address must carry them, so deployment goes through CREATE2 with a searched salt (`script/DeployFeeHook.s.sol`).

## Tests

Eleven tests on a pinned mainnet fork, against the real pool manager, position manager, Universal Router and Permit2: all four swap shapes, the split (fuzzed shares and trade sizes), owner and wallet permissions, and a wallet that refuses ETH.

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

Needs `DEPLOYER_KEY` and `FEE_WALLET_1` to `FEE_WALLET_3`. The split starts at a third each. The pool is created separately, naming the hook in its pool key.

## License

MIT
