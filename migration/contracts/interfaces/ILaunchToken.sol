// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice The parts of a token.select launch token (TokenSelectToken, v2) that MigrationVault calls.
interface ILaunchToken is IERC20 {
    /// @dev Credits msg.sender. Refunds any ETH above the target to msg.sender.
    function contribute() external payable;

    /// @dev Returns msg.sender's whole contribution. Works whenever the target has not been
    ///      reached, and after the target only once refunds have been enabled.
    function refund() external;

    /// @dev Sends msg.sender its presale allocation. Only after the token has migrated, once.
    function claimPresaleTokens() external;

    /// @dev Sends msg.sender its share of trading rewards in ETH and tokens. Reverts if there is nothing to pay.
    function claimRewards() external;

    function saleCancelled() external view returns (bool);

    function refundsEnabled() external view returns (bool);

    function targetReached() external view returns (bool);

    function migrationCompleted() external view returns (bool);

    function saleStartTime() external view returns (uint256);

    function saleEndTime() external view returns (uint256);

    /// @dev End of the listed-only phase; zero for a launch with no wallet list.
    function whitelistEndTime() external view returns (uint256);

    function isAllowed(address account) external view returns (bool);

    function isContributionActive() external view returns (bool);

    function targetETHRaise() external view returns (uint256);

    function maxContributionPerWallet() external view returns (uint256);

    function contributions(address account) external view returns (uint256);

    function MIN_CONTRIBUTION() external view returns (uint256);
}
