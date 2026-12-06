# Sigillo fee hook

A Uniswap v4 hook that charges **a share of the ETH side of every swap** in a pool that uses it, on buys and on sells: 2% to start with, never more than 5%. The fee funds development of [Sigillo](https://sigillo.cc) and is split between three team wallets.

**Status:** not audited. Deployed on Ethereum mainnet, source verified:

| | |
|---|---|
| Hook | [`0xC56914d2aF31531dA162606861BE58DADBb400Cc`](https://etherscan.io/address/0xC56914d2aF31531dA162606861BE58DADBb400Cc#code) |
| Test pool (ETH / a test token of no value, 0.3%, tick spacing 60) | pool ID `0x616617954b259186209a48269dc8f0f03bb46ea4b2faa96fe9d1eca2b5d0c92d` |
| Test token | [`0x0D3657fF48f2c0204DfE4e7A38B716A8b9833991`](https://etherscan.io/address/0x0D3657fF48f2c0204DfE4e7A38B716A8b9833991) |

The same code is on Robinhood Chain (chain 4663), source verified on Sourcify:

| | |
|---|---|
| Hook | `0x561f40C103c0951902B89CD7408abF2D98CcC0Cc` |
| Test pool (ETH / a test token, 0.3%, tick spacing 60) | pool ID `0x2251bbfadbbe2fc75f8ece296ddf79df7ac2fc8e82db9d9c15ff3f587090d18b` |
| Test token | `0x08ab09820967b7b2c40fda4c58a5f150ef880c41` |

The addresses differ between the two networks because Uniswap's pool manager, which the hook is built with, sits at a different address on each.

The hook needs no custom calldata: a swap through it is an ordinary v4 swap with empty hook data.

## What is fixed and what is not

- **The rate can never be above 5%** (`MAX_FEE_BPS = 500`). That ceiling is a constant.
- **The owner can set the rate** anywhere from zero to that ceiling with `setFee`. It applies from the next swap on. A trader's own price limit covers a change that lands just before their swap: the swap gives at least what they asked for, or it fails.
- **The owner can change the split** between the three wallets with `setShares`, which must sum to exactly 100%.
- **The owner can replace a wallet** with `setRecipient`. The wallet being replaced is paid its part of the fees collected up to that moment first, so a replacement never reaches back. Each wallet can also hand its own place to a new address.
- The rate, the split and the wallets are the owner's only powers. None of them can stop or redirect a swap. Ownership is `Ownable2Step`.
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

Fourteen tests on a pinned mainnet fork, against the real pool manager, position manager, Universal Router and Permit2: all four swap shapes, the fee and its ceiling, the split (fuzzed shares and trade sizes), owner and wallet permissions, replacing a wallet, and a wallet that refuses ETH.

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

`script/TestPool.s.sol` opens a small ETH / test-token pool on a deployed hook (`HOOK`), to see it working on a live network:

```bash
source .env && forge script script/TestPool.s.sol --tc TestPool --rpc-url "$MAINNET_RPC_URL" --broadcast
```

## License

MIT
