// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IOctantRegistry } from "src/interfaces/IOctantRegistry.sol";

/**
 * @title RegistryEpochGuard
 * @author Golem Foundation
 * @notice Constructor-only precondition for Safe batches that publish to an OctantRegistry
 * @dev MultiSendCallOnly forwards every batch item with a low-level call, and a low-level
 *      call to an address without code succeeds. A batch whose only link to the registry is
 *      `publishBatch` therefore executes "successfully" - deploying its contracts and
 *      publishing nothing - when the registry has not been deployed yet, because the epoch
 *      check inside `publishBatch` never runs.
 *
 *      Deploying this guard through the CREATE2 factory as the first item of such a batch
 *      closes that gap: the constructor reverts unless the registry has code and sits at the
 *      expected epoch, the CREATE2 factory reverts when the creation fails, and the whole
 *      Safe transaction reverts without consuming its nonce.
 *
 *      The constructor returns empty runtime code, so a passing guard leaves no contract
 *      behind (only the CREATE2 address with nonce 1).
 */
contract RegistryEpochGuard {
    error RegistryEpochGuard__RegistryNotDeployed(address registry);
    error RegistryEpochGuard__UnexpectedEpoch(uint64 expectedEpoch, uint64 actualEpoch);

    /**
     * @param registry Registry the batch is about to publish to
     * @param expectedEpoch Epoch the registry must currently be at
     */
    constructor(IOctantRegistry registry, uint64 expectedEpoch) {
        require(address(registry).code.length != 0, RegistryEpochGuard__RegistryNotDeployed(address(registry)));

        uint64 actualEpoch = registry.epoch();
        require(actualEpoch == expectedEpoch, RegistryEpochGuard__UnexpectedEpoch(expectedEpoch, actualEpoch));

        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            return(0, 0)
        }
    }
}
