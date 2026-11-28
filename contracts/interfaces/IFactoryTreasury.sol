//SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IFactoryTreasury {
    /// @dev Address the factory sends protocol proceeds to
    function treasury() external view returns (address);
}
