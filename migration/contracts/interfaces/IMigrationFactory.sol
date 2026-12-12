// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IMigrationFactory {
    function owner() external view returns (address);
    function keeper() external view returns (address);
    function weth() external view returns (address);
    function acrossSpokePool() external view returns (address);
    function ccipRouter() external view returns (address);
}
