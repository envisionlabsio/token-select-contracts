// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity >=0.8.19;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title ISablierLockupV4 (minimal, ABI-matched)
 * @notice A trimmed local interface for Sablier's V4 Lockup on Robinhood Chain (4663), containing
 *         only what StreamManager needs to encode a batch linear stream creation.
 */

/// @dev Marker interface for the Lockup address argument. StreamManager holds this as an immutable
///      and passes it to the batch contract; no methods are invoked on it directly.
interface ISablierLockup {}

library Lockup {
    struct Timestamps {
        uint40 start;
        uint40 end;
    }
}

library LockupLinear {
    struct UnlockAmounts {
        uint128 start;
        uint128 cliff;
    }
}

library BatchLockup {
    /// @dev ABI tuple order (do not reorder):
    /// sender, recipient, depositAmount, cancelable, transferable, timestamps, cliffTime,
    /// unlockAmounts, granularity, shape
    struct CreateWithTimestampsLL {
        address sender;
        address recipient;
        uint128 depositAmount;
        bool cancelable;
        bool transferable;
        Lockup.Timestamps timestamps;
        uint40 cliffTime;
        LockupLinear.UnlockAmounts unlockAmounts;
        uint40 granularity;
        string shape;
    }
}

interface ISablierBatchLockup {
    function createWithTimestampsLL(
        ISablierLockup lockup,
        IERC20 token,
        BatchLockup.CreateWithTimestampsLL[] calldata batch
    )
        external
        returns (uint256[] memory streamIds);
}
