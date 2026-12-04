// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

// 💬 ABOUT
// Gnosis Safe transaction batching script

// 🧩 MODULES
import { Script, console2, StdChains, stdJson, stdMath, StdStorage, stdStorageSafe, VmSafe } from "forge-std/Script.sol";

import { Surl } from "surl/Surl.sol";

import { IOctantRegistry } from "src/interfaces/IOctantRegistry.sol";

// ⭐️ SCRIPT
abstract contract BatchScript is Script {
    using stdJson for string;
    using Surl for *;

    //     "to": "<checksummed address>",
    //     "value": 0, // Value in wei
    //     "data": "<0x prefixed hex string>",
    //     "operation": 0,  // 0 CALL, 1 DELEGATE_CALL
    //     "safeTxGas": 0,  // Max gas to use in the transaction

    // Used by refund mechanism, not needed here
    //     "gasToken": "<checksummed address>", // Token address (hold by the Safe) to be used as a refund to the sender, if `null` is Ether
    //     "baseGas": 0,  // Gast costs not related to the transaction execution (signature check, refund payment...)
    //     "gasPrice": 0,  // Gas price used for the refund calculation
    //     "refundReceiver": "<checksummed address>", //Address of receiver of gas payment (or `null` if tx.origin)

    //     "nonce": 0,  // Nonce of the Safe, transaction cannot be executed until Safe's nonce is not equal to this nonce
    //     "contractTransactionHash": "string",  // Contract transaction hash calculated from all the field
    //     "sender": "<checksummed address>",  // Owner of the Safe proposing the transaction. Must match one of the signatures
    //     "signature": "<0x prefixed hex string>",  // One or more ethereum ECDSA signatures of the `contractTransactionHash` as an hex string

    // Not required
    //     "origin": "string"  // Give more information about the transaction, e.g. "My Custom Safe app"

    // Hash constants
    // Safe version for this script, hashes below depend on this
    string private constant VERSION = "1.3.0";

    // keccak256("EIP712Domain(uint256 chainId,address verifyingContract)");
    bytes32 private constant DOMAIN_SEPARATOR_TYPEHASH =
        0x47e79534a245952e8b16893a336b85a3d9ea9fa8c573f3d803afb92a79469218;

    // keccak256(
    //     "SafeTx(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 nonce)"
    // );
    bytes32 private constant SAFE_TX_TYPEHASH = 0xbb8310d486368db6bd6f849402fdd73ad53d316b5a4b2644ad6efe0f941286d8;

    // Deterministic deployment address of the Gnosis Safe Multisend contract, configured by chain.
    address private SAFE_MULTISEND_ADDRESS;

    // Chain ID, configured by chain.
    uint256 private chainId;

    // Safe API base URL, configured by chain.
    string private SAFE_API_BASE_URL;
    string private constant SAFE_API_MULTISIG_SEND = "/multisig-transactions/";

    // Wallet information
    bytes32 private walletType;
    uint256 private mnemonicIndex;
    bytes32 private privateKey;

    bytes32 private constant LOCAL = keccak256("local");
    bytes32 private constant LEDGER = keccak256("ledger");

    // Address to send transaction from
    address private safe;

    // Address of the sender (derived from PRIVATE_KEY or msg.sender)
    address private sender;

    enum Operation {
        CALL,
        DELEGATECALL
    }

    struct Batch {
        address to;
        uint256 value;
        bytes data;
        Operation operation;
        uint256 safeTxGas;
        uint256 baseGas;
        uint256 gasPrice;
        address gasToken;
        address refundReceiver;
        uint256 nonce;
        bytes32 txHash;
        bytes signature;
    }

    bytes[] public encodedTxns;

    // Sequential-batch support: the Safe nonce is fetched once per script run and each
    // proposed batch consumes the next nonce, so one run can propose several ordered
    // Safe transactions without racing the Safe API's read-after-write consistency.
    uint256 private cachedBaseNonce;
    bool private nonceCached;
    uint256 private proposedBatchCount;

    // Dry-run mode (DRY_RUN=true): batches are built and simulated exactly as in a real run,
    // but nothing is signed and nothing is sent to the Safe transaction service. No wallet
    // variables and no --ffi are needed.
    bool private dryRun;

    // Modifiers

    modifier isBatch(address safe_) {
        string memory chainName = vm.envString("CHAIN");

        // Handle Tenderly virtual network
        if (keccak256(bytes(chainName)) == keccak256(bytes("tenderly"))) {
            chainId = vm.envUint("CHAIN_ID");
            SAFE_API_BASE_URL = vm.envString("SAFE_API_BASE_URL");
            SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
        } else {
            // Set the chain ID
            Chain memory chain = getChain(chainName);
            chainId = chain.chainId;

            // Set the Safe API base URL and multisend address based on chain
            // Note: Safe API migrated to api.safe.global/tx-service/{network}/...
            if (chainId == 1) {
                SAFE_API_BASE_URL = "https://api.safe.global/tx-service/eth/api/v1/safes/";
                SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
            } else if (chainId == 137) {
                SAFE_API_BASE_URL = "https://api.safe.global/tx-service/polygon/api/v1/safes/";
                SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
            } else if (chainId == 5) {
                SAFE_API_BASE_URL = "https://api.safe.global/tx-service/goerli/api/v1/safes/";
                SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
            } else if (chainId == 11155111) {
                SAFE_API_BASE_URL = "https://api.safe.global/tx-service/sepolia/api/v1/safes/";
                SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
            } else if (chainId == 8453) {
                SAFE_API_BASE_URL = "https://api.safe.global/tx-service/base/api/v1/safes/";
                SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
            } else if (chainId == 42161) {
                SAFE_API_BASE_URL = "https://api.safe.global/tx-service/arbitrum/api/v1/safes/";
                SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
            } else if (chainId == 43114) {
                SAFE_API_BASE_URL = "https://api.safe.global/tx-service/avalanche/api/v1/safes/";
                SAFE_MULTISEND_ADDRESS = 0x40A2aCCbd92BCA938b02010E17A5b8929b49130D;
            } else {
                revert("Unsupported chain");
            }
        }

        // Store the provided safe address
        safe = safe_;

        // Dry-run mode never signs or sends, so no wallet is loaded
        dryRun = vm.envOr("DRY_RUN", false);
        if (dryRun) {
            sender = vm.envOr("SENDER", msg.sender);
            console2.log("DRY RUN: nothing will be signed or sent to the Safe transaction service");
            _;
            return;
        }

        // Load wallet information
        walletType = keccak256(abi.encodePacked(vm.envString("WALLET_TYPE")));
        if (walletType == LOCAL) {
            privateKey = vm.envBytes32("PRIVATE_KEY");
            // Derive sender address from private key
            sender = vm.addr(uint256(privateKey));
        } else if (walletType == LEDGER) {
            mnemonicIndex = vm.envUint("MNEMONIC_INDEX");
            // For Ledger, try to get sender from env or use msg.sender
            sender = vm.envOr("SENDER", msg.sender);
        } else {
            revert("Unsupported wallet type");
        }

        // Run batch
        _;
    }

    // Functions to consume in a script

    // Adds an encoded transaction to the batch.
    // Encodes the transaction as packed bytes of:
    // - `operation` as a `uint8` with `0` for a `call` or `1` for a `delegatecall` (=> 1 byte),
    // - `to` as an `address` (=> 20 bytes),
    // - `value` as in msg.value, sent as a `uint256` (=> 32 bytes),
    // -  length of `data` as a `uint256` (=> 32 bytes),
    // - `data` as `bytes`.
    function addToBatch(address to_, uint256 value_, bytes memory data_) internal returns (bytes memory) {
        // Add transaction to batch array
        encodedTxns.push(abi.encodePacked(Operation.CALL, to_, value_, data_.length, data_));

        // Simulate transaction and get return value
        vm.prank(safe);
        (bool success, bytes memory data) = to_.call{ value: value_ }(data_);
        if (success) {
            return data;
        } else {
            revert(string(data));
        }
    }

    // Convenience funtion to add an encoded transaction to the batch, but passes
    // 0 as the `value` (equivalent to msg.value) field.
    function addToBatch(address to_, bytes memory data_) internal returns (bytes memory) {
        // Add transaction to batch array
        encodedTxns.push(abi.encodePacked(Operation.CALL, to_, uint256(0), data_.length, data_));

        // Simulate transaction and get return value
        vm.prank(safe);
        (bool success, bytes memory data) = to_.call(data_);
        if (success) {
            return data;
        } else {
            revert(string(data));
        }
    }

    // Simulate then send a single transaction to the Safe API. If `send_` is `false`,
    // or the script runs in dry-run mode, the transaction is only simulated.
    function executeTransaction(
        address to_,
        uint256 value_,
        bytes memory data_,
        Operation operation_,
        bool send_
    ) internal returns (bytes memory result) {
        result = _simulateTransaction(to_, value_, data_, operation_);

        if (dryRun) {
            console2.log("DRY RUN: single Safe transaction simulated, not signed or sent. Target:", to_);
            return result;
        }

        if (send_) {
            Batch memory safeTx = _createSafeTx(safe, to_, value_, data_, operation_);
            safeTx = _signBatch(safe, safeTx);
            _sendBatch(safe, safeTx);
        }
    }

    // Simulate then send the batch to the Safe API. If `send_` is `false`, the
    // batch will only be simulated. In dry-run mode (DRY_RUN=true) the batch is never
    // signed or sent, whatever `send_` says; its Safe transaction is logged instead.
    function executeBatch(bool send_) internal {
        Batch memory batch = _createBatch(safe);
        // _simulateBatch(safe, batch);
        if (dryRun) {
            _logDryRunBatch(batch);
            // Count the batch so sequential batches in one run still show consecutive nonces
            proposedBatchCount++;
            return;
        }
        if (send_) {
            batch = _signBatch(safe, batch);
            _sendBatch(safe, batch);
            proposedBatchCount++;
        }
    }

    // True when the script runs with DRY_RUN=true. Only meaningful inside `isBatch`.
    function _isDryRun() internal view returns (bool) {
        return dryRun;
    }

    // Clears staged transactions so the script can build a subsequent Safe batch.
    // Simulation state from earlier batches persists, so later batches can assume
    // the earlier batches executed (they are proposed with sequential nonces).
    function _startNewBatch() internal {
        delete encodedTxns;
    }

    // Shared helpers for Safe-based deployment scripts

    function _loadSafeAddress() internal returns (address safeAddress) {
        safeAddress = vm.envOr("SAFE_ADDRESS", address(0));
        if (safeAddress == address(0)) {
            try vm.prompt("Enter Safe Address") returns (string memory res) {
                safeAddress = vm.parseAddress(res);
            } catch {
                revert("Invalid Safe Address");
            }
        }
    }

    function _computeCreate2AddressViaFactory(bytes32 salt, bytes memory creationCode) internal pure returns (address) {
        return _computeCreate2AddressViaFactory(salt, keccak256(creationCode));
    }

    function _computeCreate2AddressViaFactory(bytes32 salt, bytes32 initCodeHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", CREATE2_FACTORY, salt, initCodeHash)))));
    }

    function _addCreate2Deployment(bytes32 salt, bytes memory creationCode) internal returns (address deployedAddress) {
        bytes memory deployData = abi.encodePacked(salt, creationCode);
        bytes memory result = addToBatch(CREATE2_FACTORY, 0, deployData);
        deployedAddress = _decodeCreate2DeployerResult(result);
        return deployedAddress;
    }

    function _decodeCreate2DeployerResult(bytes memory data) internal pure returns (address) {
        if (data.length == 32) {
            return abi.decode(data, (address));
        }
        if (data.length == 20) {
            address addr;
            assembly {
                addr := shr(96, mload(add(data, 32)))
            }
            return addr;
        }
        if (data.length == 0) {
            return address(0);
        }
        revert("Unexpected CREATE2 return");
    }

    // Appends one atomic OctantRegistry publication to the current MultiSend batch.
    // Deploy scripts MUST publish CREATE2-precomputed addresses in the same Safe
    // transaction that deploys them so deployment and discovery state cannot drift.
    function _addRegistryPublication(
        address registry,
        uint64 expectedEpoch,
        IOctantRegistry.Update[] memory updates,
        string memory releaseLabel
    ) internal {
        addToBatch(registry, abi.encodeCall(IOctantRegistry.publishBatch, (expectedEpoch, updates, releaseLabel)));
    }

    // Private functions

    function _simulateTransaction(
        address to_,
        uint256 value_,
        bytes memory data_,
        Operation operation_
    ) private returns (bytes memory result) {
        vm.prank(safe);
        bool success;
        if (operation_ == Operation.CALL) {
            (success, result) = to_.call{ value: value_ }(data_);
        } else {
            if (value_ != 0) revert("Delegatecall with value");
            (success, result) = to_.delegatecall(data_);
        }
        if (!success) {
            revert(string(result));
        }
    }

    function _createSafeTx(
        address safe_,
        address to_,
        uint256 value_,
        bytes memory data_,
        Operation operation_
    ) private returns (Batch memory safeTx) {
        safeTx.to = to_;
        safeTx.value = value_;
        safeTx.data = data_;
        safeTx.operation = operation_;

        safeTx.nonce = _getNonce(safe_);
        safeTx.txHash = _getTransactionHash(safe_, safeTx);
    }

    // Encodes the stored encoded transactions into a single Multisend transaction
    function _createBatch(address safe_) private returns (Batch memory batch) {
        // Set initial batch fields
        batch.to = SAFE_MULTISEND_ADDRESS;
        batch.value = 0;
        batch.operation = Operation.DELEGATECALL;

        // Encode the batch calldata. The list of transactions is tightly packed.
        bytes memory data;
        uint256 len = encodedTxns.length;
        for (uint256 i; i < len; ++i) {
            data = bytes.concat(data, encodedTxns[i]);
        }
        batch.data = abi.encodeWithSignature("multiSend(bytes)", data);

        // Batch gas parameters can all be zero and don't need to be set

        // Get the safe nonce; sequential batches in one run consume consecutive nonces
        batch.nonce = _nextBatchNonce(safe_);

        // Get the transaction hash
        batch.txHash = _getTransactionHash(safe_, batch);
    }

    function _logDryRunBatch(Batch memory batch_) private view {
        console2.log("\nDRY RUN: batch built and simulated, NOT signed, NOT sent");
        console2.log("  Safe:", safe);
        console2.log("  To (MultiSendCallOnly, delegatecall):", batch_.to);
        console2.log("  Inner transactions:", encodedTxns.length);
        console2.log("  Calldata bytes:", batch_.data.length);
        console2.log("  Safe nonce (on-chain; queued Safe transactions are not counted):", batch_.nonce);
        console2.log("  Calldata hash:");
        console2.logBytes32(keccak256(batch_.data));
        console2.log("  Safe transaction hash at that nonce:");
        console2.logBytes32(batch_.txHash);
    }

    function _nextBatchNonce(address safe_) private returns (uint256) {
        if (!nonceCached) {
            // Dry runs read the nonce from the Safe contract so they need neither --ffi nor
            // the Safe transaction service; a real run asks the service, which also counts
            // transactions that are queued but not yet executed.
            cachedBaseNonce = dryRun ? _getSafeNonceFromContract(safe_) : _getNonce(safe_);
            nonceCached = true;
        }
        return cachedBaseNonce + proposedBatchCount;
    }

    function _signBatch(address safe_, Batch memory batch_) private returns (Batch memory) {
        // Get the typed data to sign
        string memory typedData = _getTypedData(safe_, batch_);

        // Construct the sign command
        string memory commandStart = "cast wallet sign ";
        string memory wallet;
        if (walletType == LOCAL) {
            wallet = string.concat("--private-key ", vm.toString(privateKey), " ");
        } else if (walletType == LEDGER) {
            wallet = string.concat("--ledger --mnemonic-index ", vm.toString(mnemonicIndex), " ");
        } else {
            revert("Unsupported wallet type");
        }
        string memory commandEnd = "--data ";

        // Sign the typed data from the CLI and get the signature
        string[] memory inputs = new string[](3);
        inputs[0] = "bash";
        inputs[1] = "-c";
        inputs[2] = string.concat(commandStart, wallet, commandEnd, "'", typedData, "'");
        bytes memory signature = vm.ffi(inputs);

        // Set the signature on the batch
        batch_.signature = signature;

        return batch_;
    }

    function _sendBatch(address safe_, Batch memory batch_) private {
        string memory endpoint = _getSafeAPIEndpoint(safe_);

        // Create json payload for API call to Gnosis transaction service
        string memory placeholder = "";
        placeholder.serialize("safe", safe_);
        placeholder.serialize("to", batch_.to);
        placeholder.serialize("value", batch_.value);
        placeholder.serialize("data", batch_.data);
        placeholder.serialize("operation", uint256(batch_.operation));
        placeholder.serialize("safeTxGas", batch_.safeTxGas);
        placeholder.serialize("baseGas", batch_.baseGas);
        placeholder.serialize("gasPrice", batch_.gasPrice);
        placeholder.serialize("nonce", batch_.nonce);
        placeholder.serialize("gasToken", address(0));
        placeholder.serialize("refundReceiver", address(0));
        placeholder.serialize("contractTransactionHash", batch_.txHash);
        placeholder.serialize("signature", batch_.signature);
        string memory payload = placeholder.serialize("sender", sender);

        // Send batch
        (uint256 status, bytes memory data) = endpoint.post(_getHeaders(), payload);

        if (status == 201) {
            console2.log("Batch sent successfully");
        } else {
            console2.log(string(data));
            revert("Send batch failed!");
        }
    }

    // Computes the EIP712 hash of a Safe transaction.
    // Look at https://github.com/safe-global/safe-eth-py/blob/174053920e0717cc9924405e524012c5f953cd8f/gnosis/safe/safe_tx.py#L186
    // and https://github.com/safe-global/safe-eth-py/blob/master/gnosis/eth/eip712/__init__.py
    function _getTransactionHash(address safe_, Batch memory batch_) private view returns (bytes32) {
        return
            keccak256(
                abi.encodePacked(
                    hex"1901",
                    keccak256(abi.encode(DOMAIN_SEPARATOR_TYPEHASH, chainId, safe_)),
                    keccak256(
                        abi.encode(
                            SAFE_TX_TYPEHASH,
                            batch_.to,
                            batch_.value,
                            keccak256(batch_.data),
                            batch_.operation,
                            batch_.safeTxGas,
                            batch_.baseGas,
                            batch_.gasPrice,
                            address(0),
                            address(0),
                            batch_.nonce
                        )
                    )
                )
            );
    }

    function _getTypedData(address safe_, Batch memory batch_) private returns (string memory) {
        // Create EIP712 structured data for the batch transaction to sign externally via cast

        // EIP712Domain Field Types
        string[] memory domainTypes = new string[](2);
        string memory t = "domainType0";
        vm.serializeString(t, "name", "verifyingContract");
        domainTypes[0] = vm.serializeString(t, "type", "address");
        t = "domainType1";
        vm.serializeString(t, "name", "chainId");
        domainTypes[1] = vm.serializeString(t, "type", "uint256");

        // SafeTx Field Types
        string[] memory txnTypes = new string[](10);
        t = "txnType0";
        vm.serializeString(t, "name", "to");
        txnTypes[0] = vm.serializeString(t, "type", "address");
        t = "txnType1";
        vm.serializeString(t, "name", "value");
        txnTypes[1] = vm.serializeString(t, "type", "uint256");
        t = "txnType2";
        vm.serializeString(t, "name", "data");
        txnTypes[2] = vm.serializeString(t, "type", "bytes");
        t = "txnType3";
        vm.serializeString(t, "name", "operation");
        txnTypes[3] = vm.serializeString(t, "type", "uint8");
        t = "txnType4";
        vm.serializeString(t, "name", "safeTxGas");
        txnTypes[4] = vm.serializeString(t, "type", "uint256");
        t = "txnType5";
        vm.serializeString(t, "name", "baseGas");
        txnTypes[5] = vm.serializeString(t, "type", "uint256");
        t = "txnType6";
        vm.serializeString(t, "name", "gasPrice");
        txnTypes[6] = vm.serializeString(t, "type", "uint256");
        t = "txnType7";
        vm.serializeString(t, "name", "gasToken");
        txnTypes[7] = vm.serializeString(t, "type", "address");
        t = "txnType8";
        vm.serializeString(t, "name", "refundReceiver");
        txnTypes[8] = vm.serializeString(t, "type", "address");
        t = "txnType9";
        vm.serializeString(t, "name", "nonce");
        txnTypes[9] = vm.serializeString(t, "type", "uint256");

        // Create the top level types object
        t = "topLevelTypes";
        t.serialize("EIP712Domain", domainTypes);
        string memory types = t.serialize("SafeTx", txnTypes);

        // Create the message object
        string memory m = "message";
        m.serialize("to", batch_.to);
        m.serialize("value", batch_.value);
        m.serialize("data", batch_.data);
        m.serialize("operation", uint256(batch_.operation));
        m.serialize("safeTxGas", batch_.safeTxGas);
        m.serialize("baseGas", batch_.baseGas);
        m.serialize("gasPrice", batch_.gasPrice);
        m.serialize("gasToken", address(0));
        m.serialize("refundReceiver", address(0));
        string memory message = m.serialize("nonce", batch_.nonce);

        // Create the domain object
        string memory d = "domain";
        d.serialize("verifyingContract", safe_);
        string memory domain = d.serialize("chainId", chainId);

        // Create the payload object
        string memory p = "payload";
        p.serialize("types", types);
        vm.serializeString(p, "primaryType", "SafeTx");
        p.serialize("domain", domain);
        string memory payload = p.serialize("message", message);

        payload = _stripSlashQuotes(payload);

        return payload;
    }

    function _stripSlashQuotes(string memory str_) private returns (string memory) {
        // Remove slash quotes from string
        string memory command = string.concat(
            "sed 's/",
            '\\\\"/"',
            "/g; s/",
            '\\"',
            "\\[/\\[/g; s/",
            '\\]\\"',
            "/\\]/g; s/",
            '\\"',
            "{/{/g; s/",
            '}\\"',
            "/}/g;' <<< "
        );

        string[] memory inputs = new string[](3);
        inputs[0] = "bash";
        inputs[1] = "-c";
        inputs[2] = string.concat(command, "'", str_, "'");
        bytes memory res = vm.ffi(inputs);

        return string(res);
    }

    function _getNonce(address safe_) private returns (uint256) {
        string memory endpoint = string.concat(_getSafeAPIEndpoint(safe_), "?limit=1");
        (uint256 status, bytes memory data) = endpoint.get();
        if (status == 200) {
            string memory resp = string(data);

            // Check if there are any transactions by reading count
            try vm.parseJsonUint(resp, ".count") returns (uint256 count) {
                if (count == 0) {
                    return 0; // No transactions yet
                }
                // Try to get nonce from first transaction
                try vm.parseJsonUint(resp, ".results[0].nonce") returns (uint256 nonce) {
                    return nonce + 1;
                } catch {
                    return _getSafeNonceFromContract(safe_);
                }
            } catch {
                // If count doesn't exist, try direct contract call
                return _getSafeNonceFromContract(safe_);
            }
        } else {
            // API failed, get nonce from contract
            return _getSafeNonceFromContract(safe_);
        }
    }

    // Helper to get nonce directly from Safe contract
    function _getSafeNonceFromContract(address safe_) private view returns (uint256) {
        (bool success, bytes memory data) = safe_.staticcall(abi.encodeWithSignature("nonce()"));
        if (success && data.length == 32) {
            return abi.decode(data, (uint256));
        }
        return 0; // Fallback
    }

    function _getSafeAPIEndpoint(address safe_) private view returns (string memory) {
        return string.concat(SAFE_API_BASE_URL, vm.toString(safe_), SAFE_API_MULTISIG_SEND);
    }

    function _getHeaders() private pure returns (string[] memory) {
        string[] memory headers = new string[](1);
        headers[0] = "Content-Type: application/json";
        return headers;
    }
}
