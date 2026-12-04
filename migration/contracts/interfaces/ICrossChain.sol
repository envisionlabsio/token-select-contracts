// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice The parts of Chainlink CCIP the migration uses (Client library structs and the router).
library Client {
    struct EVMTokenAmount {
        address token;
        uint256 amount;
    }

    struct Any2EVMMessage {
        bytes32 messageId;
        uint64 sourceChainSelector;
        bytes sender; // abi.encode(sender address)
        bytes data;
        EVMTokenAmount[] destTokenAmounts;
    }

    struct EVM2AnyMessage {
        bytes receiver; // abi.encode(receiver address)
        bytes data;
        EVMTokenAmount[] tokenAmounts;
        address feeToken; // address(0) pays in native ETH
        bytes extraArgs;
    }

    /// @dev GenericExtraArgsV2
    bytes4 internal constant GENERIC_EXTRA_ARGS_V2_TAG = 0x181dcf10;

    function extraArgsV2(uint256 gasLimit, bool allowOutOfOrderExecution) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(GENERIC_EXTRA_ARGS_V2_TAG, gasLimit, allowOutOfOrderExecution);
    }
}

interface ICcipRouter {
    function getFee(uint64 destinationChainSelector, Client.EVM2AnyMessage memory message) external view returns (uint256 fee);

    function ccipSend(uint64 destinationChainSelector, Client.EVM2AnyMessage calldata message) external payable returns (bytes32);

    function isChainSupported(uint64 chainSelector) external view returns (bool);
}

interface IAny2EVMMessageReceiver {
    function ccipReceive(Client.Any2EVMMessage calldata message) external;
}

/// @notice Across SpokePool deposit (V3 interface, still supported by the current spoke pools).
interface IAcrossSpokePool {
    function depositV3(
        address depositor,
        address recipient,
        address inputToken,
        address outputToken,
        uint256 inputAmount,
        uint256 outputAmount,
        uint256 destinationChainId,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityDeadline,
        bytes calldata message
    ) external payable;

    function fillDeadlineBuffer() external view returns (uint32);
}
