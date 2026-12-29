// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BridgeToken } from "../src/BridgeToken.sol";
import { CustomCrossChainBridge } from "../src/CustomCrossChainBridge.sol";

/// @dev Minimal subset of Foundry's cheatcode interface, declared locally so
///      this project has zero external dependencies.
interface Vm {
    function prank(address msgSender) external;
    function expectRevert(bytes4 revertData) external;
    function expectEmit(bool checkTopic1, bool checkTopic2, bool checkTopic3, bool checkData, address emitter) external;
}

/// @title CustomCrossChainBridgeTest
/// @notice Simulates two chains with two token+bridge pairs in one EVM:
///         chain A (native BRT, locked in bridge A) and chain B (wrapped
///         BRT, minted/burned by bridge B). The test contract plays the
///         validator/relayer by relaying deposit and burn ids between the
///         two bridges, exactly as an off-chain relayer would.
contract CustomCrossChainBridgeTest {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    // Re-declared so tests can emit expected events for expectEmit.
    event TokensLocked(
        address indexed sender,
        address indexed recipient,
        uint256 amount,
        uint256 nonce,
        uint256 destinationChainId,
        bytes32 indexed depositId
    );
    event TokensMinted(address indexed recipient, uint256 amount, bytes32 indexed depositId);

    BridgeToken internal tokenA;
    BridgeToken internal tokenB;
    CustomCrossChainBridge internal bridgeA;
    CustomCrossChainBridge internal bridgeB;

    address internal validator = address(0x9A11D);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal attacker = address(0xBAD);

    // Simulated chain ids. Neither equals the test EVM's chain id (31337),
    // so the bridges' "destination must be another chain" check passes.
    uint256 internal constant CHAIN_A = 1001;
    uint256 internal constant CHAIN_B = 1002;

    uint256 internal constant INITIAL_SUPPLY = 1_000_000 ether;
    uint256 internal constant AMOUNT = 100 ether;

    function setUp() public {
        // Chain A: native token with a real supply.
        tokenA = new BridgeToken(INITIAL_SUPPLY);
        bridgeA = new CustomCrossChainBridge(tokenA, validator);
        tokenA.setBridge(address(bridgeA));

        // Chain B: wrapped token, zero supply until the bridge mints.
        tokenB = new BridgeToken(0);
        bridgeB = new CustomCrossChainBridge(tokenB, validator);
        tokenB.setBridge(address(bridgeB));

        tokenA.transfer(alice, 10_000 ether);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev Alice locks AMOUNT on chain A (for Bob on chain B) and the
    ///      validator mints the wrapped tokens on chain B.
    function _bridgeAtoB() internal returns (bytes32 depositId) {
        vm.prank(alice);
        tokenA.approve(address(bridgeA), AMOUNT);
        vm.prank(alice);
        depositId = bridgeA.lock(AMOUNT, bob, CHAIN_B);

        vm.prank(validator);
        bridgeB.mint(depositId, bob, AMOUNT);
    }

    function _assertEq(uint256 a, uint256 b, string memory message) internal pure {
        require(a == b, message);
    }

    function _assertTrue(bool condition, string memory message) internal pure {
        require(condition, message);
    }

    // ---------------------------------------------------------------------
    // Full flows
    // ---------------------------------------------------------------------

    function test_FullFlow_LockOnA_MintOnB() public {
        uint256 aliceBefore = tokenA.balanceOf(alice);

        vm.prank(alice);
        tokenA.approve(address(bridgeA), AMOUNT);

        bytes32 expectedId = bridgeA.computeDepositId(block.chainid, alice, bob, AMOUNT, 1);
        vm.expectEmit(true, true, true, true, address(bridgeA));
        emit TokensLocked(alice, bob, AMOUNT, 1, CHAIN_B, expectedId);
        vm.prank(alice);
        bytes32 depositId = bridgeA.lock(AMOUNT, bob, CHAIN_B);

        _assertTrue(depositId == expectedId, "deposit id");
        _assertEq(tokenA.balanceOf(alice), aliceBefore - AMOUNT, "alice locked");
        _assertEq(tokenA.balanceOf(address(bridgeA)), AMOUNT, "bridge A holds locked BRT");
        _assertEq(tokenB.balanceOf(bob), 0, "nothing minted yet");

        vm.expectEmit(true, true, false, true, address(bridgeB));
        emit TokensMinted(bob, AMOUNT, depositId);
        vm.prank(validator);
        bridgeB.mint(depositId, bob, AMOUNT);

        _assertEq(tokenB.balanceOf(bob), AMOUNT, "bob received wrapped BRT");
        _assertEq(tokenB.totalSupply(), AMOUNT, "wrapped supply backed 1:1");
        _assertTrue(bridgeB.processedDeposits(depositId), "deposit marked processed");
    }

    function test_FullFlow_BurnOnB_ReleaseOnA() public {
        _bridgeAtoB();
        uint256 aliceABefore = tokenA.balanceOf(alice);

        // Bob sends the wrapped tokens back, to Alice on chain A.
        vm.prank(bob);
        bytes32 burnId = bridgeB.burn(AMOUNT, alice, CHAIN_A);

        _assertEq(tokenB.balanceOf(bob), 0, "wrapped BRT burned");
        _assertEq(tokenB.totalSupply(), 0, "wrapped supply back to zero");

        vm.prank(validator);
        bridgeA.release(burnId, alice, AMOUNT);

        _assertEq(tokenA.balanceOf(alice), aliceABefore + AMOUNT, "alice got native BRT back");
        _assertEq(tokenA.balanceOf(address(bridgeA)), 0, "bridge A drained");
        _assertTrue(bridgeA.processedBurns(burnId), "burn marked processed");
    }

    function test_PartialAmounts_AccountingStaysExact() public {
        _bridgeAtoB(); // 100 wrapped BRT minted to Bob, 100 locked in bridge A.

        // Bob returns only 40 of the 100.
        vm.prank(bob);
        bytes32 burnId = bridgeB.burn(40 ether, bob, CHAIN_A);
        vm.prank(validator);
        bridgeA.release(burnId, bob, 40 ether);

        _assertEq(tokenB.balanceOf(bob), 60 ether, "bob keeps 60 wrapped");
        _assertEq(tokenA.balanceOf(bob), 40 ether, "bob released 40 native");
        _assertEq(tokenA.balanceOf(address(bridgeA)), 60 ether, "60 still locked");
        _assertEq(tokenB.totalSupply(), tokenA.balanceOf(address(bridgeA)), "backing invariant holds");
    }

    // ---------------------------------------------------------------------
    // Replay protection
    // ---------------------------------------------------------------------

    function test_Mint_ReplaySameDepositIdReverts() public {
        bytes32 depositId = _bridgeAtoB();

        vm.prank(validator);
        vm.expectRevert(CustomCrossChainBridge.AlreadyProcessed.selector);
        bridgeB.mint(depositId, bob, AMOUNT);

        _assertEq(tokenB.balanceOf(bob), AMOUNT, "minted exactly once");
    }

    function test_Release_ReplaySameBurnIdReverts() public {
        _bridgeAtoB();
        vm.prank(bob);
        bytes32 burnId = bridgeB.burn(AMOUNT, alice, CHAIN_A);

        vm.prank(validator);
        bridgeA.release(burnId, alice, AMOUNT);

        vm.prank(validator);
        vm.expectRevert(CustomCrossChainBridge.AlreadyProcessed.selector);
        bridgeA.release(burnId, alice, AMOUNT);
    }

    // ---------------------------------------------------------------------
    // Validator-only mint / release
    // ---------------------------------------------------------------------

    function test_Mint_NonValidatorReverts() public {
        vm.prank(alice);
        tokenA.approve(address(bridgeA), AMOUNT);
        vm.prank(alice);
        bytes32 depositId = bridgeA.lock(AMOUNT, bob, CHAIN_B);

        vm.prank(attacker);
        vm.expectRevert(CustomCrossChainBridge.NotValidator.selector);
        bridgeB.mint(depositId, attacker, AMOUNT);
    }

    function test_Release_NonValidatorReverts() public {
        _bridgeAtoB();
        vm.prank(bob);
        bytes32 burnId = bridgeB.burn(AMOUNT, alice, CHAIN_A);

        vm.prank(attacker);
        vm.expectRevert(CustomCrossChainBridge.NotValidator.selector);
        bridgeA.release(burnId, attacker, AMOUNT);
    }

    function test_SetValidator_OnlyOwner_AndNewValidatorWorks() public {
        vm.prank(attacker);
        vm.expectRevert(CustomCrossChainBridge.NotOwner.selector);
        bridgeB.setValidator(attacker);

        // Owner rotates the validator; the new one can mint, the old cannot.
        address newValidator = address(0xCAFE);
        bridgeB.setValidator(newValidator);

        vm.prank(alice);
        tokenA.approve(address(bridgeA), AMOUNT);
        vm.prank(alice);
        bytes32 depositId = bridgeA.lock(AMOUNT, bob, CHAIN_B);

        vm.prank(validator);
        vm.expectRevert(CustomCrossChainBridge.NotValidator.selector);
        bridgeB.mint(depositId, bob, AMOUNT);

        vm.prank(newValidator);
        bridgeB.mint(depositId, bob, AMOUNT);
        _assertEq(tokenB.balanceOf(bob), AMOUNT, "new validator minted");
    }

    // ---------------------------------------------------------------------
    // Lock / burn / release validation
    // ---------------------------------------------------------------------

    function test_Lock_WithoutAllowanceReverts() public {
        vm.prank(alice);
        vm.expectRevert(BridgeToken.InsufficientAllowance.selector);
        bridgeA.lock(AMOUNT, bob, CHAIN_B);
    }

    function test_Lock_InsufficientBalanceReverts() public {
        uint256 tooMuch = tokenA.balanceOf(alice) + 1;
        vm.prank(alice);
        tokenA.approve(address(bridgeA), tooMuch);
        vm.prank(alice);
        vm.expectRevert(BridgeToken.InsufficientBalance.selector);
        bridgeA.lock(tooMuch, bob, CHAIN_B);
    }

    function test_Lock_ZeroAmountAndBadDestinationRevert() public {
        vm.prank(alice);
        tokenA.approve(address(bridgeA), AMOUNT);

        vm.prank(alice);
        vm.expectRevert(CustomCrossChainBridge.ZeroAmount.selector);
        bridgeA.lock(0, bob, CHAIN_B);

        vm.prank(alice);
        vm.expectRevert(CustomCrossChainBridge.ZeroAddress.selector);
        bridgeA.lock(AMOUNT, address(0), CHAIN_B);

        vm.prank(alice);
        vm.expectRevert(CustomCrossChainBridge.InvalidDestinationChain.selector);
        bridgeA.lock(AMOUNT, bob, block.chainid);
    }

    function test_Burn_InsufficientWrappedBalanceReverts() public {
        // Bob has no wrapped BRT yet.
        vm.prank(bob);
        vm.expectRevert(BridgeToken.InsufficientBalance.selector);
        bridgeB.burn(AMOUNT, bob, CHAIN_A);
    }

    function test_Release_MoreThanLockedReverts() public {
        _bridgeAtoB(); // Only AMOUNT is locked in bridge A.

        vm.prank(validator);
        vm.expectRevert(CustomCrossChainBridge.InsufficientLockedBalance.selector);
        bridgeA.release(keccak256("fake-burn"), attacker, AMOUNT + 1);
    }

    // ---------------------------------------------------------------------
    // Pause
    // ---------------------------------------------------------------------

    function test_Pause_BlocksLockMintBurnRelease() public {
        bytes32 depositId = _bridgeAtoB();

        bridgeA.pause();
        bridgeB.pause();

        vm.prank(alice);
        tokenA.approve(address(bridgeA), AMOUNT);
        vm.prank(alice);
        vm.expectRevert(CustomCrossChainBridge.ContractPaused.selector);
        bridgeA.lock(AMOUNT, bob, CHAIN_B);

        vm.prank(validator);
        vm.expectRevert(CustomCrossChainBridge.ContractPaused.selector);
        bridgeB.mint(keccak256("another-deposit"), bob, AMOUNT);

        vm.prank(bob);
        vm.expectRevert(CustomCrossChainBridge.ContractPaused.selector);
        bridgeB.burn(AMOUNT, bob, CHAIN_A);

        vm.prank(validator);
        vm.expectRevert(CustomCrossChainBridge.ContractPaused.selector);
        bridgeA.release(keccak256("another-burn"), alice, AMOUNT);

        // Unpausing restores normal operation; the earlier deposit stays used.
        bridgeA.unpause();
        bridgeB.unpause();
        _assertTrue(bridgeB.processedDeposits(depositId), "state preserved across pause");
        vm.prank(bob);
        bridgeB.burn(AMOUNT, alice, CHAIN_A);
        _assertEq(tokenB.balanceOf(bob), 0, "burn works after unpause");
    }

    function test_Pause_OnlyOwner() public {
        vm.prank(attacker);
        vm.expectRevert(CustomCrossChainBridge.NotOwner.selector);
        bridgeA.pause();

        vm.prank(attacker);
        vm.expectRevert(CustomCrossChainBridge.NotOwner.selector);
        bridgeA.unpause();
    }

    // ---------------------------------------------------------------------
    // Deposit id helper
    // ---------------------------------------------------------------------

    function test_ComputeDepositId_DeterministicAndUnique() public view {
        bytes32 id1 = bridgeA.computeDepositId(CHAIN_A, alice, bob, AMOUNT, 1);
        bytes32 id1Again = bridgeA.computeDepositId(CHAIN_A, alice, bob, AMOUNT, 1);
        bytes32 id2 = bridgeA.computeDepositId(CHAIN_A, alice, bob, AMOUNT, 2);
        bytes32 idOtherAmount = bridgeA.computeDepositId(CHAIN_A, alice, bob, AMOUNT + 1, 1);
        bytes32 idOtherSender = bridgeA.computeDepositId(CHAIN_A, bob, bob, AMOUNT, 1);
        bytes32 burnId = bridgeA.computeBurnId(CHAIN_A, alice, bob, AMOUNT, 1);

        _assertTrue(id1 == id1Again, "deterministic");
        _assertTrue(id1 != id2, "unique per nonce");
        _assertTrue(id1 != idOtherAmount, "bound to amount");
        _assertTrue(id1 != idOtherSender, "bound to sender");
        _assertTrue(id1 != burnId, "lock and burn ids are namespaced");
    }

    function test_ConsecutiveLocks_GetUniqueDepositIds() public {
        vm.prank(alice);
        tokenA.approve(address(bridgeA), AMOUNT * 2);

        vm.prank(alice);
        bytes32 first = bridgeA.lock(AMOUNT, bob, CHAIN_B);
        vm.prank(alice);
        bytes32 second = bridgeA.lock(AMOUNT, bob, CHAIN_B);

        _assertTrue(first != second, "same user/amount, different ids");
        _assertEq(bridgeA.lockNonce(), 2, "nonce increments");

        // Both deposits can be minted independently.
        vm.prank(validator);
        bridgeB.mint(first, bob, AMOUNT);
        vm.prank(validator);
        bridgeB.mint(second, bob, AMOUNT);
        _assertEq(tokenB.balanceOf(bob), AMOUNT * 2, "both minted");
    }

    // ---------------------------------------------------------------------
    // Token mint/burn restrictions
    // ---------------------------------------------------------------------

    function test_TokenMint_OnlyBridge() public {
        vm.prank(attacker);
        vm.expectRevert(BridgeToken.NotBridge.selector);
        tokenB.mint(attacker, AMOUNT);

        // Not even the token owner can mint directly.
        vm.expectRevert(BridgeToken.NotBridge.selector);
        tokenB.mint(bob, AMOUNT);
    }

    function test_TokenBurn_OnlyBridge() public {
        _bridgeAtoB();

        vm.prank(attacker);
        vm.expectRevert(BridgeToken.NotBridge.selector);
        tokenB.burn(bob, AMOUNT);

        vm.prank(bob);
        vm.expectRevert(BridgeToken.NotBridge.selector);
        tokenB.burn(bob, AMOUNT);
    }

    function test_SetBridge_OnlyOwnerAndNonZero() public {
        vm.prank(attacker);
        vm.expectRevert(BridgeToken.NotOwner.selector);
        tokenA.setBridge(attacker);

        vm.expectRevert(BridgeToken.ZeroAddress.selector);
        tokenA.setBridge(address(0));
    }

    function test_ERC20_TransferApproveTransferFrom() public {
        vm.prank(alice);
        tokenA.transfer(bob, AMOUNT);
        _assertEq(tokenA.balanceOf(bob), AMOUNT, "bob after transfer");

        vm.prank(alice);
        tokenA.approve(attacker, AMOUNT);
        vm.prank(attacker);
        tokenA.transferFrom(alice, bob, AMOUNT);
        _assertEq(tokenA.balanceOf(bob), AMOUNT * 2, "bob after transferFrom");
        _assertEq(tokenA.allowance(alice, attacker), 0, "allowance spent");
    }
}
