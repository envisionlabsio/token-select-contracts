//SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title Callback for IUniswapV3Pool#swap
/// @notice Any contract that calls IUniswapV3Pool#swap must implement this interface. Used here only
///         for the price-restore swap at migrate, which traverses empty tick space (owes ~0 tokens).
interface IUniswapV3SwapCallback {
    function uniswapV3SwapCallback(
        int256 amount0Delta,
        int256 amount1Delta,
        bytes calldata data
    ) external;
}
