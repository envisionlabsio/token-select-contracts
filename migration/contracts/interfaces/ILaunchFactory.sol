// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice The parts of the token.select launch factory (TokenSelectFactory) that MigrationVault reads.
interface ILaunchFactory {
    /// @dev True only for launches this factory created.
    function tokenSelectTokens(address token) external view returns (bool);

    /// @dev The wallet that created the launch (msg.sender of createTokenSelectToken).
    function tokenCreators(address token) external view returns (address);
}
