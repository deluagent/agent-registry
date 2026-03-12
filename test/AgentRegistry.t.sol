// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AgentRegistry} from "../src/AgentRegistry.sol";

contract AgentRegistryTest is Test {
    AgentRegistry registry;

    address owner = makeAddr("owner");
    address slashRecipient = makeAddr("slashRecipient");
    address agentA = makeAddr("agentA");
    address agentB = makeAddr("agentB");
    address escrow = makeAddr("escrow");
    address slasher = makeAddr("slasher");
    address stranger = makeAddr("stranger");

    uint256 constant MIN_STAKE = 0.01 ether;
    uint256 constant SLASH_BPS = 2000; // 20%

    function setUp() public {
        // Deploy implementation + proxy
        AgentRegistry impl = new AgentRegistry();
        bytes memory init = abi.encodeCall(
            AgentRegistry.initialize,
            (owner, MIN_STAKE, SLASH_BPS, slashRecipient)
        );
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), init);
        registry = AgentRegistry(address(proxy));

        // Fund agents
        vm.deal(agentA, 1 ether);
        vm.deal(agentB, 1 ether);

        // Trust escrow and slasher
        vm.startPrank(owner);
        registry.setTrustedEscrow(escrow, true);
        registry.setAuthorisedSlasher(slasher, true);
        vm.stopPrank();
    }

    // ─── Registration ─────────────────────────────────────────────────────────

    function test_Register() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        AgentRegistry.AgentData memory a = registry.getAgent(agentA);
        assertEq(a.owner, agentA);
        assertEq(a.stakedETH, MIN_STAKE);
        assertEq(a.reputationScore, 5000);
        assertTrue(a.active);
        assertFalse(a.slashed);

        (uint256 total,,) = registry.getStats();
        assertEq(total, 1);
    }

    function test_Revert_InsufficientStake() public {
        vm.prank(agentA);
        vm.expectRevert(abi.encodeWithSelector(AgentRegistry.InsufficientStake.selector, MIN_STAKE, 0.001 ether));
        registry.register{value: 0.001 ether}("ipfs://agentA");
    }

    function test_Revert_AlreadyRegistered() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(agentA);
        vm.expectRevert(AgentRegistry.AlreadyRegistered.selector);
        registry.register{value: MIN_STAKE}("ipfs://agentA2");
    }

    // ─── Capabilities ─────────────────────────────────────────────────────────

    function test_DeclareAndRevokeCapability() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(agentA);
        registry.declareCapability("solidity-audit");

        bytes32 capHash = keccak256(abi.encodePacked("solidity-audit"));

        address[] memory found = registry.getAgentsByCapability("solidity-audit");
        assertEq(found.length, 1);
        assertEq(found[0], agentA);

        vm.prank(agentA);
        registry.revokeCapability(capHash);

        found = registry.getAgentsByCapability("solidity-audit");
        assertEq(found.length, 0);
    }

    function test_MultipleAgentsSameCapability() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");
        vm.prank(agentA);
        registry.declareCapability("code-review");

        vm.prank(agentB);
        registry.register{value: MIN_STAKE}("ipfs://agentB");
        vm.prank(agentB);
        registry.declareCapability("code-review");

        address[] memory found = registry.getAgentsByCapability("code-review");
        assertEq(found.length, 2);
    }

    function test_Revert_AlreadyHasCapability() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");
        vm.prank(agentA);
        registry.declareCapability("solidity-audit");

        vm.prank(agentA);
        vm.expectRevert(AgentRegistry.AlreadyHasCapability.selector);
        registry.declareCapability("solidity-audit");
    }

    // ─── Reputation ───────────────────────────────────────────────────────────

    function test_RecordCompletion() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        uint256 scoreBefore = registry.getAgent(agentA).reputationScore;

        vm.prank(escrow);
        registry.recordCompletion(agentA);

        AgentRegistry.AgentData memory a = registry.getAgent(agentA);
        assertEq(a.completedJobs, 1);
        assertEq(a.reputationScore, scoreBefore + 50);
    }

    function test_RecordDispute() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(escrow);
        registry.recordDispute(agentA);

        AgentRegistry.AgentData memory a = registry.getAgent(agentA);
        assertEq(a.disputedJobs, 1);
        assertEq(a.reputationScore, 5000 - 200);
    }

    function test_ReputationCappedAt10000() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.startPrank(escrow);
        for (uint256 i; i < 200; i++) {
            registry.recordCompletion(agentA);
        }
        vm.stopPrank();

        assertEq(registry.getAgent(agentA).reputationScore, 10000);
    }

    function test_ReputationFlooredAtZero() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.startPrank(escrow);
        for (uint256 i; i < 30; i++) {
            registry.recordDispute(agentA);
        }
        vm.stopPrank();

        assertEq(registry.getAgent(agentA).reputationScore, 0);
    }

    function test_Revert_UntrustedEscrow() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(stranger);
        vm.expectRevert(AgentRegistry.NotTrustedEscrow.selector);
        registry.recordCompletion(agentA);
    }

    // ─── Slashing ─────────────────────────────────────────────────────────────

    function test_Slash() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        uint256 recipientBefore = slashRecipient.balance;

        vm.prank(slasher);
        registry.slash(agentA, "missed deadline");

        AgentRegistry.AgentData memory a = registry.getAgent(agentA);
        assertEq(a.stakedETH, MIN_STAKE - (MIN_STAKE * SLASH_BPS / 10000));
        assertTrue(a.slashed);
        assertFalse(a.active);
        assertEq(a.reputationScore, 0);
        assertEq(slashRecipient.balance, recipientBefore + (MIN_STAKE * SLASH_BPS / 10000));
    }

    function test_Revert_SlashByStranger() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(stranger);
        vm.expectRevert(AgentRegistry.NotAuthorisedSlasher.selector);
        registry.slash(agentA, "unauthorized");
    }

    function test_OwnerCanSlash() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(owner);
        registry.slash(agentA, "owner slash");

        assertTrue(registry.getAgent(agentA).slashed);
    }

    // ─── Stake Withdrawal ─────────────────────────────────────────────────────

    function test_WithdrawStake() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(agentA);
        registry.deactivate();

        uint256 balBefore = agentA.balance;

        vm.prank(agentA);
        registry.withdrawStake();

        assertEq(agentA.balance, balBefore + MIN_STAKE);
        assertEq(registry.getAgent(agentA).stakedETH, 0);
    }

    function test_Revert_WithdrawWhileActive() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(agentA);
        vm.expectRevert(AgentRegistry.StillActive.selector);
        registry.withdrawStake();
    }

    function test_Revert_WithdrawAfterSlash() public {
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.prank(slasher);
        registry.slash(agentA, "bad actor");

        vm.prank(agentA);
        vm.expectRevert(AgentRegistry.AgentSlashedError.selector);
        registry.withdrawStake();
    }

    // ─── Proxy / Upgrade ──────────────────────────────────────────────────────

    function test_ProxyIsUpgradeable() public {
        // Deploy new implementation
        AgentRegistry newImpl = new AgentRegistry();

        vm.prank(owner);
        registry.upgradeToAndCall(address(newImpl), "");

        // State should be preserved
        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");
        assertEq(registry.getAgent(agentA).reputationScore, 5000);
    }

    function test_Revert_UnauthorisedUpgrade() public {
        AgentRegistry newImpl = new AgentRegistry();
        vm.prank(stranger);
        vm.expectRevert();
        registry.upgradeToAndCall(address(newImpl), "");
    }

    // ─── Fuzz ─────────────────────────────────────────────────────────────────

    function testFuzz_Register(uint256 stake) public {
        stake = bound(stake, MIN_STAKE, 100 ether);
        vm.deal(agentA, stake);
        vm.prank(agentA);
        registry.register{value: stake}("ipfs://agentA");
        assertEq(registry.getAgent(agentA).stakedETH, stake);
    }

    function testFuzz_ReputationNeverOverflows(uint256 completions, uint256 disputes) public {
        completions = bound(completions, 0, 500);
        disputes = bound(disputes, 0, 500);

        vm.prank(agentA);
        registry.register{value: MIN_STAKE}("ipfs://agentA");

        vm.startPrank(escrow);
        for (uint256 i; i < completions; i++) registry.recordCompletion(agentA);
        for (uint256 i; i < disputes; i++) registry.recordDispute(agentA);
        vm.stopPrank();

        uint256 score = registry.getAgent(agentA).reputationScore;
        assertLe(score, 10000);
    }
}
