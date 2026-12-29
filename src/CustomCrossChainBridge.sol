// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BridgeToken } from "./BridgeToken.sol";

/// @title CustomCrossChainBridge
/// @author Uzair Baig
/// @notice A lock-and-mint / burn-and-release cross-chain bridge for BRT.
/// @dev The same bridge contract is deployed on both chains, next to a
///      {BridgeToken} on each chain:
///
///      **Chain A -> Chain B (lock and mint)**
///      1. The user approves the bridge and calls {lock} on chain A. The
///         tokens move into the bridge and a {TokensLocked} event is emitted
///         with a unique `depositId`.
///      2. An off-chain validator (relayer) watches for that event and calls
///         {mint} on chain B with the same `depositId`. The bridge mints the
///         same amount of wrapped BRT to the recipient. Each `depositId` can
///         be minted at most once, so a lock can never be claimed twice.
///
///      **Chain B -> Chain A (burn and release)**
///      1. The user calls {burn} on chain B. The wrapped BRT is destroyed and
///         a {TokensBurned} event is emitted with a unique `burnId`.
///      2. The validator calls {release} on chain A with the same `burnId`,
///         and the bridge sends the originally locked BRT to the recipient.
///         Each `burnId` can be released at most once.
///
///      Trust model: the validator is trusted. It alone decides which locks
///      and burns are real, so a compromised or dishonest validator key can
///      mint unbacked wrapped tokens or drain locked funds. Production
///      bridges replace this single key with light-client proofs, optimistic
///      verification, or a threshold of independent validators. See the
///      README for an honest discussion of these risks.
contract CustomCrossChainBridge {
    /// @notice The BRT token on this chain (native on the source chain,
    ///         wrapped on the destination chain).
    BridgeToken public immutable token;

    /// @notice Account allowed to set the validator and pause the bridge.
    address public owner;

    /// @notice The off-chain relayer allowed to call {mint} and {release}.
    address public validator;

    /// @notice When true, lock/mint/burn/release all revert.
    bool public paused;

    /// @notice Monotonic counter making every lock's `depositId` unique.
    uint256 public lockNonce;

    /// @notice Monotonic counter making every burn's `burnId` unique.
    uint256 public burnNonce;

    /// @notice Deposit ids already minted on this chain (replay protection).
    mapping(bytes32 depositId => bool) public processedDeposits;

    /// @notice Burn ids already released on this chain (replay protection).
    mapping(bytes32 burnId => bool) public processedBurns;

    /// @notice Emitted when a user locks BRT on this chain for the return of
    ///         wrapped BRT on `destinationChainId`. The validator relays
    ///         `depositId`, `recipient`, and `amount` to the other chain.
    event TokensLocked(
        address indexed sender,
        address indexed recipient,
        uint256 amount,
        uint256 nonce,
        uint256 destinationChainId,
        bytes32 indexed depositId
    );

    /// @notice Emitted when the validator mints wrapped BRT for a lock that
    ///         happened on the source chain.
    event TokensMinted(address indexed recipient, uint256 amount, bytes32 indexed depositId);

    /// @notice Emitted when a user burns wrapped BRT on this chain to unlock
    ///         native BRT on `destinationChainId`. The validator relays
    ///         `burnId`, `recipient`, and `amount` to the other chain.
    event TokensBurned(
        address indexed sender,
        address indexed recipient,
        uint256 amount,
        uint256 nonce,
        uint256 destinationChainId,
        bytes32 indexed burnId
    );

    /// @notice Emitted when the validator releases locked BRT for a burn that
    ///         happened on the destination chain.
    event TokensReleased(address indexed recipient, uint256 amount, bytes32 indexed burnId);

    event ValidatorSet(address indexed previousValidator, address indexed newValidator);
    event Paused(address indexed account);
    event Unpaused(address indexed account);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotValidator();
    error ContractPaused();
    error ZeroAddress();
    error ZeroAmount();
    error InvalidDestinationChain();
    error AlreadyProcessed();
    error InsufficientLockedBalance();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyValidator() {
        if (msg.sender != validator) revert NotValidator();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert ContractPaused();
        _;
    }

    /// @param token_ The {BridgeToken} deployed on this chain.
    /// @param validator_ The relayer address allowed to mint and release.
    /// @dev After deployment, the token owner must call
    ///      `token.setBridge(address(this))` so this bridge can mint/burn.
    constructor(BridgeToken token_, address validator_) {
        if (address(token_) == address(0) || validator_ == address(0)) revert ZeroAddress();
        token = token_;
        validator = validator_;
        owner = msg.sender;
        emit ValidatorSet(address(0), validator_);
        emit OwnershipTransferred(address(0), msg.sender);
    }

    // ---------------------------------------------------------------------
    // Id helpers (so the relayer can recompute ids off-chain)
    // ---------------------------------------------------------------------

    /// @notice Compute the unique id of a lock.
    /// @dev `keccak256(abi.encode("LOCK", sourceChainId, sender, recipient, amount, nonce))`.
    ///      The `"LOCK"` / `"BURN"` tag keeps deposit and burn ids in
    ///      separate namespaces even when every other field matches.
    function computeDepositId(uint256 sourceChainId, address sender, address recipient, uint256 amount, uint256 nonce)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode("LOCK", sourceChainId, sender, recipient, amount, nonce));
    }

    /// @notice Compute the unique id of a burn.
    /// @dev `keccak256(abi.encode("BURN", sourceChainId, sender, recipient, amount, nonce))`.
    function computeBurnId(uint256 sourceChainId, address sender, address recipient, uint256 amount, uint256 nonce)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode("BURN", sourceChainId, sender, recipient, amount, nonce));
    }

    // ---------------------------------------------------------------------
    // Chain A -> Chain B: lock and mint
    // ---------------------------------------------------------------------

    /// @notice Lock BRT on this chain to receive wrapped BRT on the
    ///         destination chain.
    /// @dev The caller must first `approve` this bridge for at least `amount`.
    /// @param amount Amount of BRT to lock.
    /// @param recipient Address that receives wrapped BRT on the destination chain.
    /// @param destinationChainId Chain id of the destination chain.
    /// @return depositId The unique id the validator relays to {mint}.
    function lock(uint256 amount, address recipient, uint256 destinationChainId)
        external
        whenNotPaused
        returns (bytes32 depositId)
    {
        _requireValidTransfer(amount, recipient, destinationChainId);

        uint256 nonce = ++lockNonce;
        depositId = computeDepositId(block.chainid, msg.sender, recipient, amount, nonce);

        emit TokensLocked(msg.sender, recipient, amount, nonce, destinationChainId, depositId);
        if (!token.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
    }

    /// @notice Mint wrapped BRT for a lock verified on the source chain.
    /// @dev Only the validator can call this. Each `depositId` mints at most
    ///      once, however many times the validator (or an attacker who
    ///      copies the call) submits it.
    /// @param depositId The id emitted by {TokensLocked} on the source chain.
    /// @param recipient Address receiving the wrapped BRT.
    /// @param amount Amount locked on the source chain.
    function mint(bytes32 depositId, address recipient, uint256 amount) external onlyValidator whenNotPaused {
        if (recipient == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (processedDeposits[depositId]) revert AlreadyProcessed();

        // Mark as processed before minting (replay protection).
        processedDeposits[depositId] = true;
        emit TokensMinted(recipient, amount, depositId);
        token.mint(recipient, amount);
    }

    // ---------------------------------------------------------------------
    // Chain B -> Chain A: burn and release
    // ---------------------------------------------------------------------

    /// @notice Burn wrapped BRT on this chain to unlock native BRT on the
    ///         destination chain.
    /// @param amount Amount of wrapped BRT to burn.
    /// @param recipient Address that receives native BRT on the destination chain.
    /// @param destinationChainId Chain id of the destination chain.
    /// @return burnId The unique id the validator relays to {release}.
    function burn(uint256 amount, address recipient, uint256 destinationChainId)
        external
        whenNotPaused
        returns (bytes32 burnId)
    {
        _requireValidTransfer(amount, recipient, destinationChainId);

        uint256 nonce = ++burnNonce;
        burnId = computeBurnId(block.chainid, msg.sender, recipient, amount, nonce);

        emit TokensBurned(msg.sender, recipient, amount, nonce, destinationChainId, burnId);
        token.burn(msg.sender, amount);
    }

    /// @notice Release locked BRT for a burn verified on the destination chain.
    /// @dev Only the validator can call this. Each `burnId` releases at most
    ///      once, and the bridge can never release more than it holds.
    /// @param burnId The id emitted by {TokensBurned} on the destination chain.
    /// @param recipient Address receiving the native BRT.
    /// @param amount Amount burned on the destination chain.
    function release(bytes32 burnId, address recipient, uint256 amount) external onlyValidator whenNotPaused {
        if (recipient == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (processedBurns[burnId]) revert AlreadyProcessed();
        if (token.balanceOf(address(this)) < amount) revert InsufficientLockedBalance();

        processedBurns[burnId] = true;
        emit TokensReleased(recipient, amount, burnId);
        if (!token.transfer(recipient, amount)) revert TransferFailed();
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    /// @notice Replace the validator (relayer) address. Owner only.
    function setValidator(address newValidator) external onlyOwner {
        if (newValidator == address(0)) revert ZeroAddress();
        emit ValidatorSet(validator, newValidator);
        validator = newValidator;
    }

    /// @notice Pause lock/mint/burn/release in an emergency. Owner only.
    function pause() external onlyOwner {
        paused = true;
        emit Paused(msg.sender);
    }

    /// @notice Resume normal operation after a pause. Owner only.
    function unpause() external onlyOwner {
        paused = false;
        emit Unpaused(msg.sender);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _requireValidTransfer(uint256 amount, address recipient, uint256 destinationChainId) internal view {
        if (amount == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        if (destinationChainId == 0 || destinationChainId == block.chainid) revert InvalidDestinationChain();
    }
}
