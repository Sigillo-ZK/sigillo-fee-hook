// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {SigilloFeeHook} from "../src/SigilloFeeHook.sol";

/// Deploys the fee hook only. The pool and its liquidity are created separately, naming this
/// hook in the pool key.
///
/// Settings, from the environment:
///   DEPLOYER_KEY       key that pays for the deployment
///   FEE_WALLET_1..3    the three team wallets
///   HOOK_OWNER         who may change the fee, the split and the wallets (default: the deployer)
///   FEE_BPS            the fee to start at, in basis points (default 200, at most 500)
///   POOL_MANAGER       Uniswap v4 pool manager (default: Ethereum mainnet's)
/// The split starts at a third each.
///
/// Usage:
///   forge script script/DeployFeeHook.s.sol --rpc-url <url> --broadcast
contract DeployFeeHook is Script {
    address constant MAINNET_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    // beforeSwap | afterSwap | beforeSwapReturnDelta | afterSwapReturnDelta
    uint160 constant FLAGS = uint160((1 << 7) | (1 << 6) | (1 << 3) | (1 << 2));

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_KEY");
        address owner = vm.envOr("HOOK_OWNER", vm.addr(pk));
        address pm = vm.envOr("POOL_MANAGER", MAINNET_POOL_MANAGER);
        require(pm.code.length > 0, "no pool manager at POOL_MANAGER on this network");
        address[3] memory wallets = [vm.envAddress("FEE_WALLET_1"), vm.envAddress("FEE_WALLET_2"), vm.envAddress("FEE_WALLET_3")];
        uint16[3] memory shares = [uint16(3334), 3333, 3333];
        uint16 feeBps = uint16(vm.envOr("FEE_BPS", uint256(200)));

        bytes32 initHash = keccak256(abi.encodePacked(type(SigilloFeeHook).creationCode, abi.encode(pm, wallets, shares, feeBps, owner)));
        address expected;
        bytes32 salt;
        for (uint256 i; i < 1_000_000; i++) {
            address a = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, bytes32(i), initHash)))));
            if (uint160(a) & 0x3FFF == FLAGS && a.code.length == 0) {
                expected = a;
                salt = bytes32(i);
                break;
            }
        }
        require(expected != address(0), "no salt found");

        vm.startBroadcast(pk);
        SigilloFeeHook hook = new SigilloFeeHook{salt: salt}(IPoolManager(pm), wallets, shares, feeBps, owner);
        vm.stopBroadcast();

        require(address(hook) == expected, "CREATE2 address mismatch");
        console2.log("SigilloFeeHook:", address(hook));
        console2.log("owner         :", owner);
        console2.log("fee (bps)     :", feeBps);
        console2.log("wallet 1 (33.34%):", wallets[0]);
        console2.log("wallet 2 (33.33%):", wallets[1]);
        console2.log("wallet 3 (33.33%):", wallets[2]);
    }
}
