// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.25;

import "forge-std/Test.sol";
import { BatchScript } from "script/helpers/BatchScript.sol";

contract DryRunTarget {
    uint256 public value;

    function set(uint256 newValue) external {
        value = newValue;
    }
}

contract DryRunBatchHarness is BatchScript {
    function proposeTwoBatches(address safe_, DryRunTarget target) external isBatch(safe_) returns (bool) {
        addToBatch(address(target), abi.encodeCall(DryRunTarget.set, (1)));
        executeBatch(true);

        _startNewBatch();
        addToBatch(address(target), abi.encodeCall(DryRunTarget.set, (2)));
        executeBatch(true);

        return _isDryRun();
    }
}

/// @dev Signing and sending both go through vm.ffi, which is disabled for tests. A run that
///      completes therefore proves that neither happened.
contract BatchScriptDryRunTest is Test {
    function test_DryRun_BuildsAndSimulatesWithoutSigningOrSending() public {
        // Arrange: dry run with no wallet variables at all; the tenderly chain path avoids
        // resolving an RPC endpoint for the chain name
        vm.setEnv("DRY_RUN", "true");
        vm.setEnv("CHAIN", "tenderly");
        vm.setEnv("CHAIN_ID", "1");
        vm.setEnv("SAFE_API_BASE_URL", "http://127.0.0.1:1/unreachable/");
        DryRunBatchHarness harness = new DryRunBatchHarness();
        DryRunTarget target = new DryRunTarget();
        address safe = makeAddr("safe");

        // Act: two batches flagged send=true
        bool wasDryRun = harness.proposeTwoBatches(safe, target);

        // Assert: both batches were simulated and the run never reached vm.ffi
        assertTrue(wasDryRun, "harness should report dry-run mode");
        assertEq(target.value(), 2, "both batches should have been simulated in order");
    }
}
