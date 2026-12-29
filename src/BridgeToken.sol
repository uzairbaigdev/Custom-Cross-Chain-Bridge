// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title BridgeToken
/// @author Uzair Baig
/// @notice The ERC-20 token moved across chains by {CustomCrossChainBridge}.
/// @dev The same token contract is deployed on both chains. On the source
///      chain it is the "native" token that users lock in the bridge; on the
///      destination chain it is the "wrapped" representation that the bridge
///      mints (and later burns on the return trip). For that reason `mint`
///      and `burn` can only be called by the bridge contract, which the owner
///      sets once after deployment with {setBridge}.
contract BridgeToken {
    string public constant name = "Bridge Token";
    string public constant symbol = "BRT";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    /// @notice Account allowed to set the bridge address (the deployer).
    address public owner;

    /// @notice The only address allowed to mint and burn: the bridge contract.
    address public bridge;

    mapping(address account => uint256) public balanceOf;
    mapping(address account => mapping(address spender => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event BridgeSet(address indexed previousBridge, address indexed newBridge);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotBridge();
    error ZeroAddress();
    error InsufficientBalance();
    error InsufficientAllowance();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyBridge() {
        if (msg.sender != bridge) revert NotBridge();
        _;
    }

    /// @param initialSupply Amount minted to the deployer. Use a positive
    ///        supply on the source chain and `0` on the destination chain,
    ///        where every token in circulation should be backed by a locked
    ///        token on the source chain.
    constructor(uint256 initialSupply) {
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
        if (initialSupply > 0) {
            _mint(msg.sender, initialSupply);
        }
    }

    /// @notice Set the bridge contract allowed to mint and burn.
    /// @dev Only the owner can call this. Setting a wrong address would let
    ///      that address mint unbacked tokens, so double-check it.
    function setBridge(address newBridge) external onlyOwner {
        if (newBridge == address(0)) revert ZeroAddress();
        emit BridgeSet(bridge, newBridge);
        bridge = newBridge;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    // ---------------------------------------------------------------------
    // Mint / burn (bridge only)
    // ---------------------------------------------------------------------

    /// @notice Mint wrapped tokens. Only the bridge can call this, after it
    ///         has verified a lock on the source chain.
    function mint(address to, uint256 value) external onlyBridge {
        _mint(to, value);
    }

    /// @notice Burn wrapped tokens from `from`. Only the bridge can call
    ///         this, as part of a user's return-trip {CustomCrossChainBridge-burn}.
    function burn(address from, uint256 value) external onlyBridge {
        if (balanceOf[from] < value) revert InsufficientBalance();
        balanceOf[from] -= value;
        totalSupply -= value;
        emit Transfer(from, address(0), value);
    }

    // ---------------------------------------------------------------------
    // ERC-20
    // ---------------------------------------------------------------------

    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        if (spender == address(0)) revert ZeroAddress();
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < value) revert InsufficientAllowance();
            allowance[from][msg.sender] = allowed - value;
        }
        _transfer(from, to, value);
        return true;
    }

    function _transfer(address from, address to, uint256 value) internal {
        if (to == address(0)) revert ZeroAddress();
        if (balanceOf[from] < value) revert InsufficientBalance();
        balanceOf[from] -= value;
        balanceOf[to] += value;
        emit Transfer(from, to, value);
    }

    function _mint(address to, uint256 value) internal {
        if (to == address(0)) revert ZeroAddress();
        totalSupply += value;
        balanceOf[to] += value;
        emit Transfer(address(0), to, value);
    }
}
