// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {MigrationPledge} from "./MigrationPledge.sol";

/**
 * @title MigrationFactory
 * @notice Owned by token.select. Creates a separate MigrationPledge for every migration, all
 *         running the same code. One deployment per source chain (Base, Ethereum, Arbitrum, BNB).
 *
 *         Migrations are created at addresses that can be worked out in advance from a salt, so
 *         the vault on Robinhood Chain can be told which pledge contract to trust before either
 *         exists. Creating a migration is the only thing token.select signs; everything after
 *         that runs in the contracts.
 */
contract MigrationFactory is Ownable2Step {
    /// @notice Code every new migration runs. Changing it does not affect migrations already created.
    address public implementation;

    /// @notice This chain's wrapped native token, Across spoke pool and Chainlink CCIP router.
    address public immutable weth;
    address public immutable acrossSpokePool;
    address public immutable ccipRouter;

    /// @notice token.select's keeper: may run a migration's arm and sell steps once its initiator
    ///         has started the sale with prepare(). Zero: only initiators can.
    address public keeper;

    address[] private _migrations;
    mapping(address => bool) public isMigration;

    event ImplementationSet(address indexed implementation);
    event KeeperSet(address indexed keeper);
    event MigrationCreated(address indexed migration, address indexed token, address indexed initiator, address vault, bytes32 salt);

    error ZeroAddress();
    error RenounceDisabled();
    error UnexpectedAddress(address migration);

    constructor(address owner_, address implementation_, address weth_, address acrossSpokePool_, address ccipRouter_) {
        if (
            owner_ == address(0) || implementation_ == address(0) || weth_ == address(0) || acrossSpokePool_ == address(0)
                || ccipRouter_ == address(0)
        ) revert ZeroAddress();
        implementation = implementation_;
        weth = weth_;
        acrossSpokePool = acrossSpokePool_;
        ccipRouter = ccipRouter_;
        _transferOwnership(owner_);
        emit ImplementationSet(implementation_);
    }

    /// @notice Disabled. With no owner, no new migrations could be created or cancelled.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /// @notice Use new code for migrations created from now on.
    function setImplementation(address implementation_) external onlyOwner {
        if (implementation_ == address(0)) revert ZeroAddress();
        implementation = implementation_;
        emit ImplementationSet(implementation_);
    }

    /// @notice Set the keeper that may arm and sell a started sale for its initiator. Zero turns it off.
    function setKeeper(address keeper_) external onlyOwner {
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    /// @notice Create a migration at the address `predictMigration(salt)` returns. The config and
    ///         venues cannot be changed afterwards.
    /// @param expected The address the vault on the launch chain was created to trust (its
    ///                 `sourcePledge`). Reverts if the migration would land anywhere else, e.g.
    ///                 because the implementation changed since predicting (AuditAgent M-4).
    function createMigration(
        MigrationPledge.Config calldata config,
        MigrationPledge.Venue[] calldata venues,
        bytes32 salt,
        address expected
    ) external onlyOwner returns (address migration) {
        migration = Clones.cloneDeterministic(implementation, salt);
        if (migration != expected) revert UnexpectedAddress(migration);
        MigrationPledge(payable(migration)).initialize(config, venues);

        _migrations.push(migration);
        isMigration[migration] = true;
        emit MigrationCreated(migration, address(config.token), config.initiator, config.vault, salt);
    }

    /// @notice Where `createMigration` with this salt will put the migration, with the current implementation.
    function predictMigration(bytes32 salt) external view returns (address) {
        return Clones.predictDeterministicAddress(implementation, salt);
    }

    function migrationCount() external view returns (uint256) {
        return _migrations.length;
    }

    function migrationAt(uint256 index) external view returns (address) {
        return _migrations[index];
    }
}
