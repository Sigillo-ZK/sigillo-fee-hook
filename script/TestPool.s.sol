// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev A plain token with no value, only there to give the test pool a second side.
contract TestToken is ERC20 {
    constructor(address to) ERC20("Test Token", "TEST") {
        _mint(to, 1_000_000 ether);
    }
}

interface IPositions {
    function initializePool(PoolKey calldata key, uint160 sqrtPriceX96) external payable returns (int24);
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
}

interface IPermit2Allowance {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// Opens a small ETH / test-token pool that uses an already deployed fee hook, so the hook can be
/// seen working on a live network: a test token, the pool (0.3% pool fee, tick spacing 60), and
/// one full-range position. 1 ETH is priced at 1,000,000 test tokens.
///
/// Settings, from the environment:
///   DEPLOYER_KEY        key that pays, and receives the position
///   HOOK                the deployed fee hook
///   POOL_ETH            ETH to put in, in wei (default 0.005 ether)
///   POSITION_MANAGER    Uniswap v4 position manager (default: Ethereum mainnet's)
///
/// Usage:
///   forge script script/TestPool.s.sol --tc TestPool --rpc-url <url> --broadcast
contract TestPool is Script {
    using PoolIdLibrary for PoolKey;

    address constant MAINNET_POSITION_MANAGER = 0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e;
    IPermit2Allowance constant PERMIT2 = IPermit2Allowance(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    uint8 constant MINT_POSITION = 0x02;
    uint8 constant SETTLE_PAIR = 0x0d;
    uint8 constant SWEEP = 0x14;
    /// @dev sqrt(1,000,000) in the pool's fixed-point form.
    uint160 constant SQRT_PRICE = uint160(1000 << 96);

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_KEY");
        address me = vm.addr(pk);
        address hook = vm.envAddress("HOOK");
        require(hook.code.length > 0, "no hook at HOOK on this network");
        IPositions positions = IPositions(vm.envOr("POSITION_MANAGER", MAINNET_POSITION_MANAGER));
        require(address(positions).code.length > 0, "no position manager on this network");
        uint256 eth = vm.envOr("POOL_ETH", uint256(0.005 ether));

        // Full range: liquidity is the ETH amount times the square root of the price, and the
        // token side is that liquidity times the square root of the price again.
        uint256 liquidity = eth * 1000;
        uint256 tokens = liquidity * 1000;

        vm.startBroadcast(pk);
        TestToken token = new TestToken(me);
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(hook)
        });
        positions.initializePool(key, SQRT_PRICE);
        token.approve(address(PERMIT2), type(uint256).max);
        PERMIT2.approve(address(token), address(positions), uint160(tokens * 101 / 100), uint48(block.timestamp + 1 hours));
        uint256 tokenId = positions.nextTokenId();
        bytes[] memory params = new bytes[](3);
        // (1% of room on each side for rounding; what is not used comes back)
        params[0] = abi.encode(key, int24(-887220), int24(887220), liquidity, uint128(eth * 101 / 100), uint128(tokens * 101 / 100), me, bytes(""));
        params[1] = abi.encode(address(0), address(token));
        params[2] = abi.encode(address(0), me);
        positions.modifyLiquidities{value: eth * 101 / 100}(
            abi.encode(abi.encodePacked(MINT_POSITION, SETTLE_PAIR, SWEEP), params), block.timestamp + 1 hours
        );
        vm.stopBroadcast();

        console2.log("test token :", address(token));
        console2.log("hook       :", hook);
        console2.log("pool id    :");
        console2.logBytes32(PoolId.unwrap(key.toId()));
        console2.log("position   :", tokenId);
        console2.log("ETH put in (wei, about):", eth);
    }
}
