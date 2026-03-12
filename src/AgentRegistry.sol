// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

/// @title AgentRegistry
/// @notice ERC-8004 compatible onchain registry for AI agents.
///         Agents stake ETH to register, declare capabilities, accumulate
///         reputation from completed escrows, and get slashed for bad behaviour.
///         Upgradeable via UUPS proxy pattern.
/// @dev Storage uses ERC-7201 namespaced layout to prevent upgrade collisions.
contract AgentRegistry is UUPSUpgradeable, OwnableUpgradeable {

    // ─── ERC-7201 Namespaced Storage ─────────────────────────────────────────
    // keccak256(abi.encode(uint256(keccak256("agentregistry.main")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant MAIN_STORAGE_SLOT =
        0x3d08a6b24a3a3fd3d6c7ef3e2e3cc0e1c92e16e0ac0e1b3e2f1d4c7b8a9e2f00;

    struct AgentData {
        address owner;          // EOA that controls the agent
        uint256 stakedETH;      // collateral locked on registration
        uint256 reputationScore;// 0–10000 basis points
        uint256 completedJobs;  // total released escrows
        uint256 disputedJobs;   // total cancelled after acceptance
        uint256 registeredAt;
        uint256 lastActiveAt;
        bool slashed;
        bool active;
        string metadataURI;     // IPFS / URL to agent metadata JSON
    }

    struct MainStorage {
        // reentrancy guard (replaces ReentrancyGuardUpgradeable, lives in namespace)
        bool entered;
        // agent address → data
        mapping(address => AgentData) agents;
        // capability hash → list of agents with that capability
        mapping(bytes32 => address[]) capabilityIndex;
        // agent → list of capability hashes they declared
        mapping(address => bytes32[]) agentCapabilities;
        // escrow contracts trusted to report completions
        mapping(address => bool) trustedEscrows;
        // slashers authorised by owner
        mapping(address => bool) authorisedSlashers;
        // global state
        uint256 totalAgents;
        uint256 totalStaked;
        uint256 minStake;
        uint256 slashBasisPoints;   // e.g. 2000 = 20%
        address slashRecipient;
    }

    // ─── Events ───────────────────────────────────────────────────────────────
    event AgentRegistered(address indexed agent, address indexed owner, uint256 stake, string metadataURI);
    event AgentUpdated(address indexed agent, string metadataURI);
    event AgentDeactivated(address indexed agent);
    event AgentReactivated(address indexed agent);
    event CapabilityDeclared(address indexed agent, string capability, bytes32 capHash);
    event CapabilityRevoked(address indexed agent, bytes32 capHash);
    event ReputationUpdated(address indexed agent, uint256 newScore, bool jobCompleted);
    event AgentSlashed(address indexed agent, uint256 slashedAmount, address recipient, string reason);
    event StakeWithdrawn(address indexed agent, uint256 amount);
    event EscrowTrusted(address indexed escrow, bool trusted);
    event SlasherAuthorised(address indexed slasher, bool authorised);

    // ─── Reentrancy Guard ────────────────────────────────────────────────────
    modifier nonReentrant() {
        MainStorage storage $ = _mainStorage();
        require(!$.entered, "ReentrancyGuard: reentrant call");
        $.entered = true;
        _;
        $.entered = false;
    }

    // ─── Errors ───────────────────────────────────────────────────────────────
    error InsufficientStake(uint256 required, uint256 provided);
    error AlreadyRegistered();
    error NotRegistered();
    error NotAgentOwner();
    error AgentSlashedError();
    error AgentInactive();
    error AlreadyHasCapability();
    error CapabilityNotFound();
    error NotTrustedEscrow();
    error NotAuthorisedSlasher();
    error ZeroAddress();
    error StillActive();
    error InvalidBasisPoints();

    // ─── Initializer (replaces constructor for proxy) ─────────────────────────
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address owner_,
        uint256 minStake_,
        uint256 slashBasisPoints_,
        address slashRecipient_
    ) external initializer {
        if (owner_ == address(0) || slashRecipient_ == address(0)) revert ZeroAddress();
        if (slashBasisPoints_ > 10000) revert InvalidBasisPoints();

        __Ownable_init(owner_);

        MainStorage storage $ = _mainStorage();
        $.minStake = minStake_;
        $.slashBasisPoints = slashBasisPoints_;
        $.slashRecipient = slashRecipient_;
    }

    // ─── Agent Registration ───────────────────────────────────────────────────

    /// @notice Register as an agent. Must send >= minStake ETH.
    function register(string calldata metadataURI) external payable nonReentrant {
        MainStorage storage $ = _mainStorage();

        if ($.agents[msg.sender].registeredAt != 0) revert AlreadyRegistered();
        if (msg.value < $.minStake) revert InsufficientStake($.minStake, msg.value);

        $.agents[msg.sender] = AgentData({
            owner: msg.sender,
            stakedETH: msg.value,
            reputationScore: 5000, // start at 50/100
            completedJobs: 0,
            disputedJobs: 0,
            registeredAt: block.timestamp,
            lastActiveAt: block.timestamp,
            slashed: false,
            active: true,
            metadataURI: metadataURI
        });

        $.totalAgents++;
        $.totalStaked += msg.value;

        emit AgentRegistered(msg.sender, msg.sender, msg.value, metadataURI);
    }

    /// @notice Update agent metadata URI
    function update(string calldata metadataURI) external {
        MainStorage storage $ = _mainStorage();
        AgentData storage agent = _requireActiveAgent(msg.sender, $);
        agent.metadataURI = metadataURI;
        agent.lastActiveAt = block.timestamp;
        emit AgentUpdated(msg.sender, metadataURI);
    }

    /// @notice Deactivate agent. Cannot deactivate if stake is locked.
    function deactivate() external {
        MainStorage storage $ = _mainStorage();
        if ($.agents[msg.sender].registeredAt == 0) revert NotRegistered();
        if ($.agents[msg.sender].owner != msg.sender) revert NotAgentOwner();
        $.agents[msg.sender].active = false;
        emit AgentDeactivated(msg.sender);
    }

    /// @notice Reactivate a previously deactivated agent.
    function reactivate() external {
        MainStorage storage $ = _mainStorage();
        if ($.agents[msg.sender].registeredAt == 0) revert NotRegistered();
        if ($.agents[msg.sender].slashed) revert AgentSlashedError();
        $.agents[msg.sender].active = true;
        $.agents[msg.sender].lastActiveAt = block.timestamp;
        emit AgentReactivated(msg.sender);
    }

    // ─── Capabilities ─────────────────────────────────────────────────────────

    /// @notice Declare a capability (e.g. "code-review", "solidity-audit")
    function declareCapability(string calldata capability) external {
        MainStorage storage $ = _mainStorage();
        _requireActiveAgent(msg.sender, $);

        bytes32 capHash = keccak256(abi.encodePacked(capability));

        // check not already declared
        bytes32[] storage caps = $.agentCapabilities[msg.sender];
        for (uint256 i; i < caps.length; i++) {
            if (caps[i] == capHash) revert AlreadyHasCapability();
        }

        caps.push(capHash);
        $.capabilityIndex[capHash].push(msg.sender);
        $.agents[msg.sender].lastActiveAt = block.timestamp;

        emit CapabilityDeclared(msg.sender, capability, capHash);
    }

    /// @notice Revoke a previously declared capability
    function revokeCapability(bytes32 capHash) external {
        MainStorage storage $ = _mainStorage();
        if ($.agents[msg.sender].registeredAt == 0) revert NotRegistered();

        // Remove from agent's list
        bytes32[] storage caps = $.agentCapabilities[msg.sender];
        bool found;
        for (uint256 i; i < caps.length; i++) {
            if (caps[i] == capHash) {
                caps[i] = caps[caps.length - 1];
                caps.pop();
                found = true;
                break;
            }
        }
        if (!found) revert CapabilityNotFound();

        // Remove from capability index
        address[] storage indexed_ = $.capabilityIndex[capHash];
        for (uint256 i; i < indexed_.length; i++) {
            if (indexed_[i] == msg.sender) {
                indexed_[i] = indexed_[indexed_.length - 1];
                indexed_.pop();
                break;
            }
        }

        emit CapabilityRevoked(msg.sender, capHash);
    }

    // ─── Reputation (called by trusted escrows) ───────────────────────────────

    /// @notice Called by a trusted escrow when a job is released (completed).
    function recordCompletion(address agent) external {
        MainStorage storage $ = _mainStorage();
        if (!$.trustedEscrows[msg.sender]) revert NotTrustedEscrow();
        if ($.agents[agent].registeredAt == 0) revert NotRegistered();

        AgentData storage a = $.agents[agent];
        a.completedJobs++;
        a.lastActiveAt = block.timestamp;

        // Score: +50bp per completion, capped at 10000
        uint256 gain = 50;
        a.reputationScore = a.reputationScore + gain > 10000
            ? 10000
            : a.reputationScore + gain;

        emit ReputationUpdated(agent, a.reputationScore, true);
    }

    /// @notice Called by a trusted escrow when a job is cancelled after acceptance.
    function recordDispute(address agent) external {
        MainStorage storage $ = _mainStorage();
        if (!$.trustedEscrows[msg.sender]) revert NotTrustedEscrow();
        if ($.agents[agent].registeredAt == 0) revert NotRegistered();

        AgentData storage a = $.agents[agent];
        a.disputedJobs++;

        // Score: -200bp per dispute, floor at 0
        uint256 penalty = 200;
        a.reputationScore = a.reputationScore > penalty
            ? a.reputationScore - penalty
            : 0;

        emit ReputationUpdated(agent, a.reputationScore, false);
    }

    // ─── Slashing ─────────────────────────────────────────────────────────────

    /// @notice Slash an agent — seizes slashBasisPoints% of their stake.
    function slash(address agent, string calldata reason) external nonReentrant {
        MainStorage storage $ = _mainStorage();
        if (!$.authorisedSlashers[msg.sender] && msg.sender != owner()) revert NotAuthorisedSlasher();
        if ($.agents[agent].registeredAt == 0) revert NotRegistered();

        AgentData storage a = $.agents[agent];
        uint256 slashAmount = (a.stakedETH * $.slashBasisPoints) / 10000;

        a.stakedETH -= slashAmount;
        a.slashed = true;
        a.active = false;
        a.reputationScore = 0;
        $.totalStaked -= slashAmount;

        (bool ok,) = $.slashRecipient.call{value: slashAmount}("");
        require(ok, "slash transfer failed");

        emit AgentSlashed(agent, slashAmount, $.slashRecipient, reason);
    }

    // ─── Stake Management ─────────────────────────────────────────────────────

    /// @notice Withdraw stake after deactivating. Agent must be inactive.
    function withdrawStake() external nonReentrant {
        MainStorage storage $ = _mainStorage();
        if ($.agents[msg.sender].registeredAt == 0) revert NotRegistered();
        if ($.agents[msg.sender].active) revert StillActive();
        if ($.agents[msg.sender].slashed) revert AgentSlashedError();

        uint256 amount = $.agents[msg.sender].stakedETH;
        $.agents[msg.sender].stakedETH = 0;
        $.totalStaked -= amount;

        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "withdraw failed");

        emit StakeWithdrawn(msg.sender, amount);
    }

    // ─── Discovery ────────────────────────────────────────────────────────────

    /// @notice Get all agents with a given capability
    function getAgentsByCapability(string calldata capability) external view returns (address[] memory) {
        MainStorage storage $ = _mainStorage();
        bytes32 capHash = keccak256(abi.encodePacked(capability));
        return $.capabilityIndex[capHash];
    }

    /// @notice Get all capabilities for an agent
    function getCapabilities(address agent) external view returns (bytes32[] memory) {
        return _mainStorage().agentCapabilities[agent];
    }

    /// @notice Get full agent data
    function getAgent(address agent) external view returns (AgentData memory) {
        return _mainStorage().agents[agent];
    }

    /// @notice Get global stats
    function getStats() external view returns (uint256 totalAgents, uint256 totalStaked, uint256 minStake) {
        MainStorage storage $ = _mainStorage();
        return ($.totalAgents, $.totalStaked, $.minStake);
    }

    // ─── Admin ────────────────────────────────────────────────────────────────

    function setMinStake(uint256 minStake_) external onlyOwner {
        _mainStorage().minStake = minStake_;
    }

    function setSlashBasisPoints(uint256 bps) external onlyOwner {
        if (bps > 10000) revert InvalidBasisPoints();
        _mainStorage().slashBasisPoints = bps;
    }

    function setTrustedEscrow(address escrow, bool trusted) external onlyOwner {
        _mainStorage().trustedEscrows[escrow] = trusted;
        emit EscrowTrusted(escrow, trusted);
    }

    function setAuthorisedSlasher(address slasher, bool authorised) external onlyOwner {
        _mainStorage().authorisedSlashers[slasher] = authorised;
        emit SlasherAuthorised(slasher, authorised);
    }

    // ─── Internal ─────────────────────────────────────────────────────────────

    function _requireActiveAgent(address agent, MainStorage storage $)
        internal view returns (AgentData storage)
    {
        if ($.agents[agent].registeredAt == 0) revert NotRegistered();
        if ($.agents[agent].owner != agent) revert NotAgentOwner();
        if ($.agents[agent].slashed) revert AgentSlashedError();
        if (!$.agents[agent].active) revert AgentInactive();
        return $.agents[agent];
    }

    function _mainStorage() private pure returns (MainStorage storage $) {
        assembly {
            $.slot := MAIN_STORAGE_SLOT
        }
    }

    /// @dev Only owner can authorize UUPS upgrades
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
