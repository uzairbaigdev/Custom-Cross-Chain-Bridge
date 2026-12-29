// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BridgeToken } from "../src/BridgeToken.sol";
import { CustomCrossChainBridge } from "../src/CustomCrossChainBridge.sol";

/// @dev Minimal subset of Foundry's cheatcode interface, declared locally so
///      this project has zero external dependencies.
interface Vm {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envAddress(string calldata name) external returns (address);
    function envOr(string calldata name, uint256 defaultValue) external returns (uint256);
}

/// @title DeployCustomCrossChainBridge
/// @notice Deploys BridgeToken + CustomCrossChainBridge on ONE chain and
///         wires the bridge as the token's minter/burner. Run it once on
///         each chain:
///
///         Source chain (native BRT, real supply):
///           VALIDATOR=0xYourRelayer INITIAL_SUPPLY=1000000000000000000000000 \
///           forge script script/DeployCustomCrossChainBridge.s.sol:DeployCustomCrossChainBridge \
///             --rpc-url <SOURCE_RPC_URL> --private-key $PRIVATE_KEY --broadcast
///
///         Destination chain (wrapped BRT, zero supply — every token there
///         must be minted against a lock on the source chain):
///           VALIDATOR=0xYourRelayer INITIAL_SUPPLY=0 \
///           forge script script/DeployCustomCrossChainBridge.s.sol:DeployCustomCrossChainBridge \
///             --rpc-url <DESTINATION_RPC_URL> --private-key $PRIVATE_KEY --broadcast
///
/// @dev `VALIDATOR` (required) is the relayer address allowed to mint and
///      release. `INITIAL_SUPPLY` (optional, base units, 18 decimals)
///      defaults to 1,000,000 BRT minted to the deployer.
contract DeployCustomCrossChainBridge {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    function run() external returns (BridgeToken token, CustomCrossChainBridge bridge) {
        address validator = vm.envAddress("VALIDATOR");
        uint256 initialSupply = vm.envOr("INITIAL_SUPPLY", 1_000_000 ether);

        vm.startBroadcast();
        token = new BridgeToken(initialSupply);
        bridge = new CustomCrossChainBridge(token, validator);
        token.setBridge(address(bridge));
        vm.stopBroadcast();
    }
}
