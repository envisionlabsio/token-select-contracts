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

    // ---- launch terms, fixed at construction (TokenSelectToken v2 public getters)
    function initialSupply() external view returns (uint256);

    function presaleAllocation() external view returns (uint256);

    function teamAllocation() external view returns (uint256);

    function marketingAllocation() external view returns (uint256);

    function communityRewardsAllocation() external view returns (uint256);

    function creatorFeeNoReferrer() external view returns (uint256);

    function creatorFeeWithReferrer() external view returns (uint256);

    function holderFeeRate() external view returns (uint256);

    /// @dev Team, marketing and community vesting: start delay and duration of each, in seconds.
    function getVestingSchedules() external view returns (uint40, uint40, uint40, uint40, uint40, uint40);

    /// @dev Team, marketing and community stream recipients.
    function getStreamRecipients() external view returns (address, address, address);

    /// @dev The StreamManager that turns the allocations into Sablier streams after migration.
    function streamManager() external view returns (address);
}

/// @notice The parts of token.select's StreamManager the vault reads.
interface IStreamManager {
    function getStreamIds(address tokenContract) external view returns (uint256[] memory);

    function getSablierAddresses() external view returns (address lockupAddress, address batchLockupAddress);
}

/// @notice The parts of Sablier Lockup the vault calls. Anyone may withdraw a stream to its recipient.
interface ISablierLockup {
    function getRecipient(uint256 streamId) external view returns (address);

    function withdrawMax(uint256 streamId, address to) external payable returns (uint128);
}
