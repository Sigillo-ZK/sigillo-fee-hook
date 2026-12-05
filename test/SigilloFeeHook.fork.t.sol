// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SigilloFeeHook} from "../src/SigilloFeeHook.sol";

contract TestToken is ERC20 {
    constructor(address to) ERC20("Test", "TEST") {
        _mint(to, 10_000_000 ether);
    }
}

struct ExactInputSingle {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    bytes hookData;
}

struct ExactOutputSingle {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountOut;
    uint128 amountInMaximum;
    bytes hookData;
}

interface IPositions {
    function initializePool(PoolKey calldata key, uint160 sqrtPriceX96) external payable returns (int24);
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
}

interface IRouterV4 {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPermit2Allowance {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// @dev A team wallet that cannot receive ETH until it is told to.
contract Stubborn {
    bool public open;

    function setOpen(bool v) external {
        open = v;
    }

    function move(SigilloFeeHook hook, uint256 index, address to) external {
        hook.setRecipient(index, to);
    }

    receive() external payable {
        require(open, "closed");
    }
}

/// @dev The fee hook in a real ETH/token pool on a pinned mainnet fork, traded through the real
/// Universal Router. Every swap shape must leave exactly 2% of its ETH side in the hook.
/// Skipped without an RPC URL.
contract SigilloFeeHookForkTest is Test {
    IPoolManager constant PM = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IPositions constant POSITIONS = IPositions(0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e);
    IRouterV4 constant ROUTER = IRouterV4(0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af);
    IPermit2Allowance constant PERMIT2 = IPermit2Allowance(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    uint256 constant FORK_BLOCK = 26_551_000;
    uint160 constant FLAGS = uint160((1 << 7) | (1 << 6) | (1 << 3) | (1 << 2));

    uint8 constant MINT_POSITION = 0x02;
    uint8 constant SWAP_EXACT_IN_SINGLE = 0x06;
    uint8 constant SWAP_EXACT_OUT_SINGLE = 0x08;
    uint8 constant SETTLE_ALL = 0x0c;
    uint8 constant SETTLE_PAIR = 0x0d;
    uint8 constant TAKE_ALL = 0x0f;
    uint8 constant SWEEP = 0x14;

    SigilloFeeHook hook;
    TestToken token;
    PoolKey key;
    address deployer = makeAddr("deployer");
    address bob = makeAddr("bob");
    address[3] team = [makeAddr("team1"), makeAddr("team2"), makeAddr("team3")];
    address hookOwner = makeAddr("hookOwner");

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);
        // Well-known test addresses can carry code on mainnet. Start them clean.
        vm.etch(deployer, "");
        vm.etch(bob, "");
        token = new TestToken(deployer);
        for (uint256 i; i < 3; i++) {
            vm.etch(team[i], "");
            vm.deal(team[i], 0);
        }

        hook = _deployHook(team, [uint16(5000), 3000, 2000]);
        key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        POSITIONS.initializePool(key, uint160(100 << 96)); // 1 ETH = 10,000 tokens

        vm.deal(deployer, 101 ether);
        vm.startPrank(deployer);
        token.approve(address(PERMIT2), type(uint256).max);
        PERMIT2.approve(address(token), address(POSITIONS), type(uint160).max, type(uint48).max);
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(key, int24(-887220), int24(887220), uint256(1e22), uint128(101 ether), uint128(1_010_000 ether), deployer, bytes(""));
        params[1] = abi.encode(address(0), address(token));
        params[2] = abi.encode(address(0), deployer);
        POSITIONS.modifyLiquidities{value: 101 ether}(abi.encode(abi.encodePacked(MINT_POSITION, SETTLE_PAIR, SWEEP), params), block.timestamp);
        token.transfer(bob, 50_000 ether);
        vm.stopPrank();
        assertEq(address(hook).balance, 0, "adding liquidity is not taxed");

        vm.deal(bob, 10 ether);
        vm.startPrank(bob);
        token.approve(address(PERMIT2), type(uint256).max);
        PERMIT2.approve(address(token), address(ROUTER), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    /// @dev The hook's address has to carry its permissions, so the salt is searched for.
    function _deployHook(address[3] memory wallets, uint16[3] memory shares_) internal returns (SigilloFeeHook h) {
        bytes32 initHash = keccak256(abi.encodePacked(type(SigilloFeeHook).creationCode, abi.encode(PM, wallets, shares_, uint16(200), hookOwner)));
        for (uint256 i; i < 500_000; i++) {
            address a = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), bytes32(i), initHash)))));
            if (uint160(a) & 0x3FFF == FLAGS && a.code.length == 0) {
                h = new SigilloFeeHook{salt: bytes32(i)}(PM, wallets, shares_, uint16(200), hookOwner);
                assertEq(address(h), a);
                return h;
            }
        }
        revert("no salt found");
    }

    // ── swaps through the Universal Router ──

    function _router(uint8 action, bytes memory swap, address currencyIn, uint256 maxIn, address currencyOut) internal view returns (bytes memory) {
        bytes[] memory params = new bytes[](3);
        params[0] = swap;
        params[1] = abi.encode(currencyIn, maxIn);
        params[2] = abi.encode(currencyOut, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(abi.encodePacked(action, SETTLE_ALL, TAKE_ALL), params);
        return abi.encodeCall(IRouterV4.execute, (hex"10", inputs, block.timestamp));
    }

    function _exactIn(address who, bool buy, uint128 amountIn) internal returns (bool ok) {
        bytes memory swap = abi.encode(ExactInputSingle(key, buy, amountIn, 0, ""));
        bytes memory data = _router(SWAP_EXACT_IN_SINGLE, swap, buy ? address(0) : address(token), amountIn, buy ? address(token) : address(0));
        vm.prank(who);
        (ok,) = address(ROUTER).call{value: buy ? amountIn : 0}(data);
    }

    function _exactOut(address who, bool buy, uint128 amountOut, uint128 maxIn) internal returns (bool ok) {
        bytes memory swap = abi.encode(ExactOutputSingle(key, buy, amountOut, maxIn, ""));
        bytes memory data = _router(SWAP_EXACT_OUT_SINGLE, swap, buy ? address(0) : address(token), maxIn, buy ? address(token) : address(0));
        vm.prank(who);
        (ok,) = address(ROUTER).call{value: buy ? maxIn : 0}(data);
    }

    // ── the fee, in all four swap shapes ──

    function test_Fee_BuyWithExactEth() public {
        assertTrue(_exactIn(bob, true, 1 ether));
        assertEq(address(hook).balance, 0.02 ether, "2% of the ETH paid");
    }

    function test_Fee_SellExactTokens() public {
        uint256 before = bob.balance;
        assertTrue(_exactIn(bob, false, 10_000 ether));
        uint256 received = bob.balance - before;
        uint256 fee = address(hook).balance;
        assertEq(fee, (received + fee) * 200 / 10_000, "2% of the ETH the pool paid out");
        assertGt(fee, 0);
    }

    function test_Fee_BuyExactTokens() public {
        uint256 pool = address(PM).balance;
        uint256 bal = token.balanceOf(bob);
        assertTrue(_exactOut(bob, true, 5_000 ether, 2 ether));
        assertEq(token.balanceOf(bob), bal + 5_000 ether);
        uint256 fee = address(hook).balance;
        assertEq(fee, (address(PM).balance - pool) * 200 / 10_000, "2% of the ETH that went to the pool");
        assertGt(fee, 0);
    }

    function test_Fee_SellForExactEth() public {
        uint256 before = bob.balance;
        assertTrue(_exactOut(bob, false, 0.5 ether, 20_000 ether));
        assertEq(bob.balance - before, 0.5 ether);
        assertEq(address(hook).balance, 0.01 ether, "2% of the ETH asked for");
    }

    function testFuzz_Fee_BuyAnySize(uint96 ethIn) public {
        ethIn = uint96(bound(ethIn, 1000, 5 ether));
        assertTrue(_exactIn(bob, true, ethIn));
        assertEq(address(hook).balance, uint256(ethIn) * 200 / 10_000);
    }

    // ── paying the team ──

    function test_Distribute_SplitsByShares_AnyoneCanCall() public {
        _exactIn(bob, true, 1 ether);
        uint256[3] memory due = hook.pending();
        assertEq(due[0], 0.01 ether);
        assertEq(due[1], 0.006 ether);
        assertEq(due[2], 0.004 ether);

        vm.prank(makeAddr("anyone"));
        hook.distribute();
        assertEq(team[0].balance, 0.01 ether);
        assertEq(team[1].balance, 0.006 ether);
        assertEq(team[2].balance, 0.004 ether);
        assertEq(address(hook).balance, 0);
    }

    function testFuzz_Distribute_PaysOutEveryWei(uint16 a, uint16 b, uint96 ethIn) public {
        a = uint16(bound(a, 0, 10_000));
        b = uint16(bound(b, 0, 10_000 - a));
        ethIn = uint96(bound(ethIn, 1000, 5 ether));
        vm.prank(hookOwner);
        hook.setShares([a, b, 10_000 - a - b]);
        _exactIn(bob, true, ethIn);
        uint256 fee = address(hook).balance;
        hook.distribute();
        assertEq(team[0].balance + team[1].balance + team[2].balance, fee);
        assertEq(address(hook).balance, 0);
        if (a == 0) assertEq(team[0].balance, 0);
    }

    function test_SetShares_OnlyOwner_MustSumTo100_DoesNotReachBack() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, team[0]));
        vm.prank(team[0]);
        hook.setShares([uint16(10_000), 0, 0]);

        vm.startPrank(hookOwner);
        vm.expectRevert(SigilloFeeHook.SharesMustSumTo100Pct.selector);
        hook.setShares([uint16(5000), 3000, 1999]);
        vm.stopPrank();

        // fees collected before the change keep the old division
        _exactIn(bob, true, 1 ether);
        vm.prank(hookOwner);
        hook.setShares([uint16(0), 0, 10_000]);
        _exactIn(bob, true, 1 ether);
        hook.distribute();
        assertEq(team[0].balance, 0.01 ether);
        assertEq(team[1].balance, 0.006 ether);
        assertEq(team[2].balance, 0.004 ether + 0.02 ether);
    }

    function test_AWalletThatRefusesEth_NeverBlocksTradesOrTheOthers() public {
        Stubborn stubborn = new Stubborn();
        vm.prank(team[0]);
        hook.setRecipient(0, address(stubborn));

        assertTrue(_exactIn(bob, true, 1 ether), "trading goes on");
        hook.distribute();
        assertEq(address(stubborn).balance, 0);
        assertEq(team[1].balance, 0.006 ether);
        assertEq(team[2].balance, 0.004 ether);
        assertEq(hook.owed(0), 0.01 ether, "kept for it");

        // it hands its place to a wallet that works, and what was waiting follows
        address fresh = makeAddr("fresh");
        stubborn.move(hook, 0, fresh);
        hook.pay(0);
        assertEq(fresh.balance, 0.01 ether);
        assertEq(address(hook).balance, 0);
    }

    function test_SetFee_OnlyOwner_NeverAbove5Percent_AppliesFromTheNextSwap() public {
        assertEq(hook.feeBps(), 200);
        assertEq(hook.MAX_FEE_BPS(), 500);

        vm.expectRevert();
        vm.prank(team[0]);
        hook.setFee(100);

        vm.expectRevert(SigilloFeeHook.FeeAboveMaximum.selector);
        vm.prank(hookOwner);
        hook.setFee(501);

        // a swap at 2%, then the ceiling, then nothing at all
        assertTrue(_exactIn(bob, true, 1 ether));
        assertEq(address(hook).balance, 0.02 ether);
        vm.prank(hookOwner);
        hook.setFee(500);
        assertTrue(_exactIn(bob, true, 1 ether));
        assertEq(address(hook).balance, 0.02 ether + 0.05 ether, "5% from the next swap, nothing reaching back");
        vm.prank(hookOwner);
        hook.setFee(0);
        assertTrue(_exactIn(bob, true, 1 ether));
        assertEq(address(hook).balance, 0.07 ether, "a fee of zero takes nothing and the swap still goes through");
    }

    function test_SetRecipient_TheWalletItselfOrTheOwner_NobodyElse() public {
        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        hook.setRecipient(0, stranger);

        // one team wallet cannot take another's place
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, team[1]));
        vm.prank(team[1]);
        hook.setRecipient(0, team[1]);

        vm.expectRevert(SigilloFeeHook.ZeroAddress.selector);
        vm.prank(team[0]);
        hook.setRecipient(0, address(0));
        vm.expectRevert(SigilloFeeHook.ZeroAddress.selector);
        vm.prank(hookOwner);
        hook.setRecipient(0, address(0));

        // a wallet hands its own place on
        address next = makeAddr("next");
        vm.prank(team[0]);
        hook.setRecipient(0, next);
        assertEq(hook.recipients(0), next);
        // and has no say over it afterwards
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, team[0]));
        vm.prank(team[0]);
        hook.setRecipient(0, team[0]);
    }

    function test_SetRecipient_ByTheOwner_PaysTheOldWalletFirst() public {
        assertTrue(_exactIn(bob, true, 1 ether)); // 0.02 ETH of fees: 0.01, 0.006, 0.004
        address fresh = makeAddr("fresh");
        vm.prank(hookOwner);
        hook.setRecipient(0, fresh);
        assertEq(hook.recipients(0), fresh);
        assertEq(team[0].balance, 0.01 ether, "the replaced wallet got its part up to that moment");
        assertEq(fresh.balance, 0);

        // from here on the new wallet is the one paid
        assertTrue(_exactIn(bob, true, 1 ether));
        hook.distribute();
        assertEq(team[0].balance, 0.01 ether);
        assertEq(fresh.balance, 0.01 ether);
        assertEq(team[1].balance, 0.012 ether);
        assertEq(team[2].balance, 0.008 ether);
        assertEq(address(hook).balance, 0);
    }

    function test_SetRecipient_ByTheOwner_AWalletThatRefusesEthLosesNothingToTheHook() public {
        Stubborn stubborn = new Stubborn();
        vm.prank(team[0]);
        hook.setRecipient(0, address(stubborn));
        assertTrue(_exactIn(bob, true, 1 ether));

        // it cannot be paid, so the owner replacing it cannot be stopped by it either:
        // its part stays with the place and goes to the new address
        address fresh = makeAddr("fresh");
        vm.prank(hookOwner);
        hook.setRecipient(0, fresh);
        assertEq(address(stubborn).balance, 0);
        assertEq(hook.owed(0), 0.01 ether);
        hook.distribute();
        assertEq(fresh.balance, 0.01 ether);
        assertEq(address(hook).balance, 0);
    }

    function test_OnlyThePoolManagerCallsTheHook() public {
        IPoolManager.SwapParams memory p = IPoolManager.SwapParams(true, -1 ether, 0);
        vm.expectRevert(SigilloFeeHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), key, p, "");
    }
}
